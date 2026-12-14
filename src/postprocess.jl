# --- Folders ---
# Aggregates of one run: Output/Seed<seed>/Aggregates/<run folder without the area>/ (one file per area and metric)
aggregates_folder(cfg, area::Symbol; root = OUTPUT_PATH) =
    joinpath(root, "Seed$(cfg.run.random_seed)", "Aggregates", replace(output_folder_name(cfg, area), "_$(area)" => ""))

# Summaries of one seed (peaks, tariff comparison, area averages)
summary_folder(cfg; root = OUTPUT_PATH) = joinpath(root, "Seed$(cfg.run.random_seed)", "Summary")

areas_of(cfg) = cfg.data.area == :all ? [:SE1, :SE2, :SE3, :SE4] : [cfg.data.area]

# Aggregate name => result column; EV columns are summed over the EVs of a house (suffixes _1, _2);
# a column missing from a run (no EVs, no export, no V2G) gives zeros
const METRICS = ["houseload" => "load", "baseline" => "baseline", "optimized" => "optimized", "buy_el" => "buy", "sell_el" => "sell",
                 "logged" => "logged_ev", "driving" => "demand_ev", "charge" => "charge_ev", "public_charge" => "public_charge_ev",
                 "discharge" => "discharge_ev"]

# --- Main functions ---
# Wide CSVs per area and metric (one column per house in selection order, plus sum) of the run set by the config files
# (as for runmodel); metrics: subset of METRICS names (REGAL reads houseload, baseline, optimized);
# <area>_ev_mapping.csv: house and EVs of each column
function collect_results(config_files...; selection = nothing, root = OUTPUT_PATH, metrics = first.(METRICS))
    cfg = load_configs(config_files...)
    unknown = setdiff(metrics, first.(METRICS))
    isempty(unknown) || error("Unknown metrics $(join(unknown, ", ")); choose from $(join(first.(METRICS), ", ")).")
    houses_df = selection === nothing ? read_final_selection(cfg) : read_selection(selection)

    for area in areas_of(cfg)
        run_folder = joinpath(root, "Seed$(cfg.run.random_seed)", "AllRuns", output_folder_name(cfg, area))
        isdir(run_folder) || (@warn "No results in $run_folder, skipped."; continue)
        agg_folder = aggregates_folder(cfg, area; root)
        mkpath(agg_folder)

        aggs    = Dict(name => DataFrame() for name in metrics)
        mapping = DataFrame(profile = String[], household = String[], ev_id = String[])     # legacy header: profile = column x<i>
        for row in eachrow(houses_df)
            spec = ev_spec(row, cfg.ev.n)
            file = joinpath(run_folder, output_file_name(cfg, area, row.profile, spec))
            isfile(file) || (@warn "No result for $(row.profile) in $run_folder (REGAL needs matching sets)."; continue)
            df  = CSV.read(file, DataFrame)
            col = "x$(nrow(mapping) + 1)"
            push!(mapping, (col, row.profile, join([ev_name(e, s) for (e, s) in spec], "_")))
            for (name, src) in METRICS
                name in metrics || continue
                cols = [c for c in names(df) if c == src || startswith(c, src * "_")]   # src, or src_1 and src_2
                aggs[name][!, col] = isempty(cols) ? zeros(nrow(df)) : sum(df[!, c] for c in cols)
                aggs[name].time = df.time
            end
        end
        nrow(mapping) == 0 && (@warn "No results to aggregate in $run_folder."; continue)

        for (name, df) in aggs
            df.sum = sum(eachcol(select(df, Not(:time))))
            CSV.write(joinpath(agg_folder, "$(area)_aggregates_$(name).csv"), select(df, :time, Not(:time)))
        end
        CSV.write(joinpath(agg_folder, "$(area)_ev_mapping.csv"), mapping)
        println("Saved aggregates of $(nrow(mapping)) houses ($(join(metrics, ", "))): $agg_folder")
    end
end

# Monthly peak (max grid draw) and dip (max export) per house and of the sum, in kW, from the optimized aggregates;
# all areas in Summary/peaks_<run folder without area>.csv
function find_peaks(config_files...; root = OUTPUT_PATH)
    cfg = load_configs(config_files...)
    summary = DataFrame(month = Symbol[], area = Symbol[], column = String[], peak = Float64[], dip = Float64[])

    for area in areas_of(cfg)
        file = joinpath(aggregates_folder(cfg, area; root), "$(area)_aggregates_optimized.csv")
        isfile(file) || (@warn "No optimized aggregate $file, skipped."; continue)
        opt = CSV.read(file, DataFrame)

        for m in MONTHS
            rows = findall(in(MONTH_TIMESTEPS[m]), opt.time)
            isempty(rows) && continue
            for c in names(opt, Not(:time))
                x = opt[rows, c]
                push!(summary, (m, area, c, maximum(x) * 4, max(0.0, -minimum(x)) * 4))   # kWh/15-min → kW
            end
        end
    end

    folder = summary_folder(cfg; root)
    mkpath(folder)
    file = joinpath(folder, "peaks_$(replace(output_folder_name(cfg, :all), "_all" => "")).csv")
    CSV.write(file, summary)
    println("Saved monthly peaks and dips: $file")
    return summary
end

# Monthly peak of the sum (all houses), averaged over the areas, for each power tariff with peaks of this config
function compare_tariffs(config_files...; root = OUTPUT_PATH)
    cfg = load_configs(config_files...)
    out = DataFrame(month = MONTHS)
    
    for (label, power) in (("No Tariff", :none), ("Daytime Tariff", :daytime), ("All Hours Tariff", :allhours), ("Collective Tariff", :collective))
        c = (; cfg..., tariff = (; cfg.tariff..., power))
        file = joinpath(summary_folder(c; root), "peaks_$(replace(output_folder_name(c, :all), "_all" => "")).csv")
        isfile(file) || continue
        s = filter(r -> r.column == "sum", CSV.read(file, DataFrame))
        avg = combine(groupby(s, :month), :peak => (p -> sum(p) / length(p)) => label)
        out = leftjoin(out, transform(avg, :month => ByRow(Symbol) => :month), on = :month)
    end

    file = joinpath(summary_folder(cfg; root), "tariff_comparison_$(replace(output_folder_name(cfg, :all), r"_all_Tariff\d" => "")).csv")
    CSV.write(file, out)
    println("Saved tariff comparison: $file")
    return out
end

# Unweighted average over SE1–SE4 of each aggregate's sum column, in Summary/area_avg_<run folder without area>.csv
function average_over_areas(config_files...; root = OUTPUT_PATH, metrics = first.(METRICS))
    cfg = load_configs(config_files...)
    avg = DataFrame()

    for name in metrics
        sums = [CSV.read(joinpath(aggregates_folder(cfg, a; root), "$(a)_aggregates_$(name).csv"), DataFrame) for a in (:SE1, :SE2, :SE3, :SE4)]
        avg.time = sums[1].time
        avg[!, name] = sum(s.sum for s in sums) ./ 4
    end

    folder = summary_folder(cfg; root)
    mkpath(folder)
    file = joinpath(folder, "area_avg_$(replace(output_folder_name(cfg, :all), "_all" => "")).csv")
    CSV.write(file, avg)
    println("Saved area averages: $file")
    return avg
end