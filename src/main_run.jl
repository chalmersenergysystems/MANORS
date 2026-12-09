# --- Output naming ---
# Tariff value and index for output file names
const LEGACY_POWER_VALUE = 7.4                    # €/kW/month, power tariff of the legacy runs (no _PT suffix)
const TARIFF_INDEX = Dict(:none => 0, :daytime => 1, :allhours => 2) # output Tariff<k>

# Folder name for one area: Seed<seed>_<area>_Tariff<k>, plus _PT<power_value> if it isn't 7.4
function output_folder_name(cfg, area::Symbol)
    (; tariff) = cfg
    name = "Seed$(cfg.run.random_seed)_$(area)_Tariff$(TARIFF_INDEX[tariff.power])"
    tariff.power_value != LEGACY_POWER_VALUE && (name *= "_PT$(tariff.power_value)")
    return name
end

# File name for one house, legacy pattern MANORS_<area>_<profile>_Tariff<k>.csv
output_file_name(cfg, area, load_profile) = "MANORS_$(area)_$(load_profile)_Tariff$(TARIFF_INDEX[cfg.tariff.power]).csv"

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
# Run every house of the selection in each area of cfg.data.area (config files: see load_configs, e.g. runmodel("test.toml"))
# Selection: `selection` (a selection CSV, for tests), else Input/house_selection_seed<seed>_final.csv
# Returns Dict((area, profile) => (; status, total_cost, peak, results)): total_cost in €, peak in kW per month
function runmodel(config_files...; selection = nothing, root = OUTPUT_PATH)
    cfg = load_configs(config_files...)
    (; save, verbose) = cfg.run
    seed = cfg.run.random_seed

    # House selection
    if selection !== nothing
        isfile(selection) || error("Selection file $selection not found.")
        houses_df = read_selection(selection)
        println("Using the house selection $selection: $(nrow(houses_df)) houses.")
    else
        houses_df = read_final_selection(seed)
        houses_df === nothing && error("No final selection $(final_selection_file(seed)): the first 2-EV run makes it.")
        println("Using the final house selection: $(nrow(houses_df)) houses ($(final_selection_file(seed))).")
    end

    # Input data, read once for all houses
    println("Reading input data...")
    inputs = read_input_data(cfg.data.price_year)
    tariffs = cfg.tariff.kwh_charges ? read_tariffs(cfg.tariff.year) : nothing      # €/MWh excl. VAT per area × dwelling

    areas = cfg.data.area == :all ? [:SE1, :SE2, :SE3, :SE4] : [cfg.data.area]
    all_results = Dict{Tuple, Any}()

    for area in areas
        println("\n=============== Running model for area: $area with tariff: $(cfg.tariff.power) ===============")
        output_folder = save ? prepare_output_folder(cfg, area; root) : nothing

        for (i, row) in enumerate(eachrow(houses_df))
            load_profile = Symbol(row.profile)
            fuse_size    = row.fuse
            key          = (area, load_profile)
            println("\nRun $i/$(nrow(houses_df)) | area=$area | load=$load_profile | fuse=$(fuse_size)A")

            t_build = @elapsed begin
                model, params, vars, _ = makemodel(load_profile, fuse_size, area, cfg; inputs, tariffs)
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
                if selection === nothing
                    @warn "Model not optimal ($status) for load=$load_profile, a house of the final selection: " *
                          "this run will NOT have the same houses as the others (REGAL needs matching sets)."
                else
                    @warn "Model not optimal ($status) for load=$load_profile."
                end
                all_results[key] = (; status, total_cost = missing, peak = missing, results = missing)
                continue
            end

            # Results (kWh/15-min); baseline = load and optimized = buy until extensions add terms
            (; TIME, loadHH) = params
            (; Buy, Peak, TotCost) = vars
            total_cost = round(value(TotCost), digits=2)
            load = [round(loadHH[t], digits=2) for t in TIME]
            buy  = [round(value(Buy[t]), digits=2) for t in TIME]
            results_df = DataFrame(time = collect(TIME), load = load, buy = buy, baseline = load, optimized = buy)

            if save
                output_file = joinpath(output_folder, output_file_name(cfg, area, load_profile))
                CSV.write(output_file, results_df)
                println("Total cost = $total_cost  →  $(output_file)")
            else
                println("Total cost = $total_cost  (not saved)")
            end

            peak = Dict(m => value(Peak[m]) for m in MONTHS)
            all_results[key] = (; status, total_cost, peak, results = save ? missing : results_df)   # saved runs: the CSV is the result
        end
    end

    return all_results
end