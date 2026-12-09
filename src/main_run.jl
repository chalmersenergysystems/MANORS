# --- Output naming ---
# Tariff value and index for output file names
const LEGACY_POWER_VALUE = 7.4                    # €/kW/month, power tariff of the legacy runs (no _PT suffix)
const TARIFF_INDEX = Dict(:none => 0, :daytime => 1, :allhours => 2) # output Tariff<k>

# Folder suffix per number of EVs (no suffix = no EV, as the article folders)
const EV_SUFFIX = Dict(0 => "", 1 => "_1EV", 2 => "_2EV")

# Folder name for one area: Seed<seed>_<area>_Tariff<k>, plus _PT<power_value> if it isn't 7.4
function output_folder_name(cfg, area::Symbol)
    (; tariff) = cfg
    name = "Seed$(cfg.run.random_seed)_$(area)_Tariff$(TARIFF_INDEX[tariff.power])" * EV_SUFFIX[cfg.ev.n]
    tariff.power_value != LEGACY_POWER_VALUE && (name *= "_PT$(tariff.power_value)")
    return name
end

# File name: MANORS_<area>_<profile>[_EV_<ids>]_Tariff<k>.csv; ev_spec = [(ev_id, week_shift), ...], empty = no EV
function output_file_name(cfg, area::Symbol, load_profile, ev_spec)
    ev_part = isempty(ev_spec) ? "" : "_EV_" * join([ev_name(e, s) for (e, s) in ev_spec], "_")
    return "MANORS_$(area)_$(load_profile)$(ev_part)_Tariff$(TARIFF_INDEX[cfg.tariff.power]).csv"
end

# --- Output folder ---
# Create the output folder and save the merged config; stop if it holds results of other settings
function prepare_output_folder(cfg, area::Symbol; root = OUTPUT_PATH)
    folder = joinpath(root, "Seed$(cfg.run.random_seed)", "AllRuns", output_folder_name(cfg, area))
    file   = joinpath(folder, "config.toml")
    current = config_dict((; cfg..., data = (; cfg.data..., area)))
    comparable(d) = Dict(t => (t == "run" ? filter(p -> p.first ∉ ("verbose", "save"), v) : v) for (t, v) in d)

    if isfile(file)
        saved = TOML.parsefile(file)
        if comparable(saved) != comparable(current)
            diffs = ["[$t] $k: saved $(repr(get(get(saved, t, Dict()), k, nothing))), now $(repr(v))"
                     for (t, tab) in comparable(current) for (k, v) in tab
                     if get(get(comparable(saved), t, Dict()), k, nothing) != v]
            error("$folder holds results of a different configuration:\n  " * join(diffs, "\n  "))
        end
    elseif isdir(folder) && any(endswith(".csv"), readdir(folder))
        error("$folder holds result CSVs but no config.toml; move them away or choose other settings.")
    else
        mkpath(folder)
        open(io -> TOML.print(io, current; sorted = true), file, "w")
    end
    return folder
end

# --- Run ---
# Run each house of the selection in each area (selection: `selection`, else the final one in Input/house_selection/;
# without it, a full-year 2-EV run fixes it and saves it to <root>/Seed<seed>/).
# Returns Dict((area, profile) => (; status, total_cost, peak, results))
function runmodel(config_files...; selection = nothing, root = OUTPUT_PATH)
    cfg = load_configs(config_files...)
    (; save, verbose) = cfg.run
    seed = cfg.run.random_seed

    # House selection
    pending = joinpath(root, "Seed$seed", basename(final_selection_file(seed)))     # selection fixed by this run, not yet in Input/
    fixing  = false
    if selection !== nothing
        isfile(selection) || error("Selection file $selection not found.")
        houses_df = read_selection(selection)
        println("Using the house selection $selection: $(nrow(houses_df)) houses.")
    elseif isfile(final_selection_file(seed))
        houses_df = read_final_selection(seed)
        println("Using the final house selection: $(nrow(houses_df)) houses ($(final_selection_file(seed))).")
    else
        isfile(pending) && error("No final selection in Input/house_selection/, but $pending exists: move it there to use it.")
        isfile(selection_file(seed)) || error("No house selection: run make_house_selection(n_houses = ..., seed = $seed) first.")
        cfg.ev.n == 2 || error("No final selection yet: run 2 EVs first (it fixes the houses for all runs).")
        (cfg.run.first_step, cfg.run.last_step) == (1, 35040) ||
            error("No final selection yet: the run that fixes it must cover the full year.")
        houses_df = read_candidates(seed)
        fixing    = true
        println("Fixing the house selection: first $(houses_df.n_houses[1]) of $(nrow(houses_df)) candidates that solve with 2 EVs.")
    end
    n_target = fixing ? houses_df.n_houses[1] : nrow(houses_df)                     # houses to keep

    # Input data, read once for all houses
    println("Reading input data...")
    inputs = read_input_data(cfg.data.price_year)
    tariffs = cfg.tariff.kwh_charges ? read_tariffs(cfg.tariff.year) : nothing      # €/MWh excl. VAT per area × dwelling
    evdata = cfg.ev.n > 0 ? read_EV_data() : nothing

    areas = cfg.data.area == :all ? [:SE1, :SE2, :SE3, :SE4] : [cfg.data.area]
    all_results = Dict{Tuple, Any}()

    for area in areas
        println("\n=============== Running model for area: $area with tariff: $(cfg.tariff.power) ===============")
        output_folder = save ? prepare_output_folder(cfg, area; root) : nothing

        solved = Int[]          # rows of houses_df that solved (fixing only)

        for (i, row) in enumerate(eachrow(houses_df))
            fixing && length(solved) == n_target && break

            load_profile = Symbol(row.profile)
            fuse_size = row.fuse
            key       = (area, load_profile)
            spec      = ev_spec(row, cfg.ev.n)
            ev_ids    = first.(spec)
            ev_shifts = Dict(spec)
            println("\nRun $i/$(nrow(houses_df)) | area=$area | load=$load_profile | fuse=$(fuse_size)A | " *
                    "EV=$(isempty(spec) ? "none" : join([ev_name(e, s) for (e, s) in spec], ", "))")

            t_build = @elapsed begin
                model, params, vars, _ = makemodel(load_profile, fuse_size, area, cfg;
                                                   inputs, tariffs, evdata, ev_ids, ev_shifts)
            end
            t_solve = @elapsed optimize!(model)
            verbose && println("Build $(round(t_build, digits=2)) s, solve $(round(t_solve, digits=2)) s")

            # Not optimal: print the IIS if the solver gives one, record the house without results
            status = termination_status(model)
            if status != MOI.OPTIMAL
                try
                    compute_conflict!(model)
                    if get_attribute(model, MOI.ConflictStatus()) == MOI.CONFLICT_FOUND
                        iis_model, _ = copy_conflict(model)
                        print(iis_model)
                    end
                catch err
                    @warn "No IIS: $(sprint(showerror, err))"
                end
                note = fixing ? ": house left out of the selection." :
                       selection === nothing ? ", a house of the final selection: this run will NOT have the same houses as the others (REGAL needs matching sets)." : "."
                @warn "Model not optimal ($status) for load=$load_profile and EV=$(join(ev_ids, ", "))" * note
                all_results[key] = (; status, total_cost = missing, peak = missing, results = missing)
                continue
            end

            fixing && push!(solved, i)

            # Results (kWh/15-min)
            (; TIME, loadHH) = params
            (; Buy, Peak, TotCost) = vars
            total_cost = round(value(TotCost), digits=2)
            buy        = [round(value(Buy[t]), digits=2) for t in TIME]

            # Logged EV charging (grid side) for the baseline; 0 without EVs (kWh/15-min)
            loggedEV(t) = params.use_EV ? sum(params.logged_chargeEV[ev][t] for ev in params.EV) : 0.0

            results_df = DataFrame(
                time      = collect(TIME),
                load      = [round(loadHH[t], digits=2) for t in TIME],
                buy       = buy,
                baseline  = [round(loadHH[t] + loggedEV(t), digits=2) for t in TIME],
                optimized = buy,
            )

            # Per-EV output columns: unsuffixed for 1 EV, _1/_2 for 2 EVs
            if params.use_EV
                (; EV, driving_demandEV, logged_chargeEV, eta_chargeEV) = params
                (; ChargeEV, PublicChargeEV, SocEV) = vars
                for (i_ev, ev) in enumerate(EV)
                    col = length(EV) == 1 ? "" : "_$i_ev"
                    results_df[!, "demand_ev$col"]        = [round(driving_demandEV[ev][t],                     digits=2) for t in TIME]
                    results_df[!, "logged_ev$col"]        = [round(logged_chargeEV[ev][t],                      digits=2) for t in TIME]
                    results_df[!, "charge_ev$col"]        = [round(value(ChargeEV[t, ev]) * eta_chargeEV,       digits=2) for t in TIME]
                    results_df[!, "public_charge_ev$col"] = [round(value(PublicChargeEV[t, ev]) * eta_chargeEV, digits=2) for t in TIME]
                    results_df[!, "soc_ev$col"]           = [round(value(SocEV[t, ev]),                         digits=2) for t in TIME]
                end
            end

            if save
                output_file = joinpath(output_folder, output_file_name(cfg, area, load_profile, spec))
                CSV.write(output_file, results_df)
                println("Total cost = $total_cost  →  $(output_file)")
            else
                println("Total cost = $total_cost  (not saved)")
            end

            peak = Dict(m => value(Peak[m]) for m in MONTHS)
            all_results[key] = (; status, total_cost, peak, results = save ? missing : results_df)   # saved runs: the CSV is the result
        end

        if fixing
            # The houses that solved become the final selection, also for the next areas of this run
            length(solved) < n_target && @warn "Only $(length(solved)) of $(nrow(houses_df)) candidates solved, fewer than $n_target."
            final = houses_df[solved, :]
            final.order = 1:nrow(final)
            mkpath(dirname(pending))
            CSV.write(pending, final)
            println("\nSaved the final house selection ($(nrow(final)) houses): $pending\nMove it to Input/house_selection/ to use it in later runs.")
            houses_df, fixing = final, false
        end
    end

    return all_results
end