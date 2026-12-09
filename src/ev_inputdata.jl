# --- Helper functions ---
# Nominal battery capacity per EV (kWh); missing → mean of the others
function read_battery_cap(ids)
    info = CSV.read(joinpath(EV_FOLDER, "ID_Category_List_EP.csv"), DataFrame)
    cap = Dict(String(r[1]) => r["Nominal Battery Capacity"] for r in eachrow(info))
    capacity = [get(cap, id, missing) for id in ids]
    nocap = ids[ismissing.(capacity)]
    if !isempty(nocap)
        avg = round(sum(skipmissing(capacity)) / count(!ismissing, capacity), digits=1)
        @warn "No battery capacity for EV(s) $(join(nocap, ", ")): using the mean of the others, $avg kWh."
        capacity = coalesce.(capacity, avg)
    end
    return Dict(Symbol(id) => c for (id, c) in zip(ids, capacity))
end

# --- Main functions ---
# EV input data (kWh/15-min, one column per EV): home share, trip energy, logged charging; battery capacity (kWh)
function read_EV_data()
    # One column per EV, one row per 15 min (id_timestamp column optional)
    homeshare = CSV.read(joinpath(EV_FOLDER, "homeshare.csv"), DataFrame)
    tripenergy = CSV.read(joinpath(EV_FOLDER, "tripenergy.csv"), DataFrame)
    chargeenergy = CSV.read(joinpath(EV_FOLDER, "chargeenergy.csv"), DataFrame)
    ids = all_ev_ids()
    for (name, df) in (("homeshare", homeshare), ("tripenergy", tripenergy))
        miss = setdiff(ids, names(df)); isempty(miss) || error("$name.csv lacks EV(s) $(join(miss, ", ")).")
    end
    homeshare, tripenergy, chargeenergy = (select(df, intersect(["id_timestamp"], names(df)), ids) for df in (homeshare, tripenergy, chargeenergy))
    battery_cap = read_battery_cap(ids)

    # Fix driving demand, trips are negative in the data
    for ev in ids
        tripenergy[!, ev] = max.(-tripenergy[!, ev], 0.0)
    end

    # Clean up DataFrames and convert to AxisArrays
    homeshare, tripenergy, chargeenergy = (df_to_axisarray(df_cleanup!(df)) for df in (homeshare, tripenergy, chargeenergy))

    return (; battery_cap, homeshare, tripenergy, chargeenergy)
end