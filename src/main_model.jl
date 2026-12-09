# --- Configuration ---
const CONFIG_DIR   = joinpath(@__DIR__, "configs")
const DEFAULT_TOML = joinpath(CONFIG_DIR, "default.toml")

# Merge default.toml with override files (later wins); reject unknown keys and wrong types; return a nested NamedTuple.
function load_configs(files...)
    merged = TOML.parsefile(DEFAULT_TOML)
    errs = String[]
    for f in files
        path = normpath(isabspath(f) ? f : joinpath(CONFIG_DIR, f))
        path == normpath(DEFAULT_TOML) && continue
        for (table, entries) in TOML.parsefile(path)
            if !haskey(merged, table) || !(entries isa AbstractDict)
                push!(errs, "$f: unknown table [$table] (tables: $(join(sort(collect(keys(merged))), ", ")))")
                continue
            end
            for (k, v) in entries
                if !haskey(merged[table], k)
                    push!(errs, "$f: unknown key [$table] $k (keys: $(join(sort(collect(keys(merged[table]))), ", ")))")
                    continue
                end
                d = merged[table][k]
                d isa Float64 && v isa Integer && (v = Float64(v))
                if typeof(v) != typeof(d)
                    push!(errs, "$f: [$table] $k = $(repr(v)) is a $(typeof(v)), expected a $(typeof(d))")
                    continue
                end
                merged[table][k] = v
            end
        end
    end
    isempty(errs) || error("Invalid configuration:\n  " * join(errs, "\n  "))

    nt(d) = NamedTuple(Symbol(k) => v for (k, v) in d)
    cfg = NamedTuple(Symbol(t) => nt(v) for (t, v) in merged)
    (; run, data, solver, tariff) = cfg

    # Value checks (all reported at once)
    check(ok, msg) = ok || push!(errs, msg)
    check(1 <= run.first_step <= run.last_step <= 35040, "[run] need 1 <= first_step <= last_step <= 35040, got $(run.first_step), $(run.last_step)")
    check(data.price_year in 2021:2024, "[data] price_year must be between 2021 and 2024, got $(data.price_year)")
    check(data.area in ("SE1", "SE2", "SE3", "SE4", "all"), "[data] area must be SE1, SE2, SE3, SE4 or all, got \"$(data.area)\"")
    check(solver.name in ("Gurobi", "HiGHS"), "[solver] name must be Gurobi or HiGHS, got \"$(solver.name)\"")
    check(tariff.power in ("none", "daytime", "allhours"), "[tariff] power must be none, daytime or allhours, got \"$(tariff.power)\"")
    check(tariff.power_value >= 0, "[tariff] power_value must be >= 0 €/kW/month, got $(tariff.power_value)")
    check(tariff.vat >= 1.0, "[tariff] vat must be >= 1.0, got $(tariff.vat)")
    check(tariff.year in 2021:2027, "[tariff] year must be between 2021 and 2027, got $(tariff.year)")

    # Warnings for unusual but allowed configurations
    # Allowed (power_value has no effect with power = none)
    tariff.power == "none" && tariff.power_value != 7.4 &&
        @warn "[tariff] power_value = $(tariff.power_value) has no effect with power = none (results equal the plain Tariff0 run)."
    # Allowed (spot prices and tariff record cover different years), but easy to miss
    tariff.kwh_charges && tariff.year != data.price_year &&
        @warn "[tariff] year = $(tariff.year) differs from [data] price_year = $(data.price_year): " *
              "$(data.price_year) spot prices with $(tariff.year) energy tax and exchange rate."

    return (; cfg..., 
            solver = (; solver..., name = Symbol(solver.name)),
            data   = (; data...,   area = Symbol(data.area)),
            tariff = (; tariff..., power = Symbol(tariff.power)),
            )
end

# Config as a TOML-ready Dict (Symbols back to Strings), for saving next to the outputs
config_dict(x::NamedTuple) = Dict(String(k) => config_dict(v) for (k, v) in pairs(x))
config_dict(x::Symbol)     = String(x)
config_dict(x)             = x

# Parameters of one house; every time series is indexed by step t in TIME
function makeparameters(load_profile, fuse_size, area::Symbol, cfg; inputs, tariffs=nothing)
    (; first_step, last_step) = cfg.run
    (; kwh_charges, vat, power, power_value) = cfg.tariff               # vat: factor (1.0 = off), power_value: €/kW/month
    (; price, profiles) = inputs

    TIME    = first_step:last_step
    DAYTIME = [t for t in TIME if (t - 1) % 96 in 28:79]                # 07:00-19:45 of each day

    elprice      = AxisArray(getproperty(price, area)[TIME], TIME)      # €/MWh, spot price excl. VAT
    kwh_charges && tariffs === nothing && error("kwh_charges = true needs the tariff table: pass tariffs = read_tariffs(cfg.tariff.year).")
    # Price of a bought kWh as the household pays it: VAT on spot + per-kWh grid charges (house rates of the area)
    transfer, energy_tax = kwh_charges ? (tariffs[(area, :house, :transfer)], tariffs[(area, :house, :energy_tax)]) : (0.0, 0.0)  # €/MWh excl. VAT
    buy_price    = AxisArray([vat * (elprice[t] + transfer + energy_tax) for t in TIME], TIME)    # €/MWh incl. VAT

    loadHH       = profiles.loadHH[TIME, load_profile]                  # kWh/15-min; rows keyed by step (profile time column)

    maxpower     = fuse_size * FUSE_TO_POWER_FACTOR                     # kW, fuse limit
    overload_tol = 0.10                                                 # 10% overload tolerance applied at the bound

    power_tariff = power == :none ? 0.0 : power_value                   # €/kW/month
    TIMESLICES   = power == :none    ? Int[]   :                        # steps that set the monthly peak
                   power == :daytime ? DAYTIME : TIME

    core = (; TIME, TIMESLICES, loadHH, buy_price, maxpower, overload_tol, power_tariff)

    return core
end

# Define decision variables for buying electricity from the grid and peak demand
function makevariables(model, params)
    (; TIME, maxpower, overload_tol) = params

    @variables model begin
        TotCost                                                         # €
        0 <= Buy[t in TIME]  <= maxpower / 4 * (1 + overload_tol)       # kWh/15-min, fuse limit
        0 <= Peak[m in MONTHS]                                           # kW
    end

    return (; TotCost, Buy, Peak)
end

# Define main constraints: household energy balance, monthly peak for power tariff, and total cost
function makeconstraints(model, vars, params)
    (; TIME, TIMESLICES, loadHH, buy_price, power_tariff) = params
    (; TotCost, Buy, Peak) = vars

    @constraints model begin
        BalanceHH[t in TIME],
            Buy[t] == loadHH[t]                                                     # kWh/15-min

        PeakPower[m in MONTHS, t in intersect(MONTH_TIMESTEPS[m], TIMESLICES)],
            Peak[m] >= Buy[t] * 4                                                   # kW
        
        Totalcosts,
            TotCost == sum(Buy[t] * buy_price[t] for t in TIME) * kWh_to_MWh +
                       sum(Peak[m] * power_tariff for m in MONTHS)                   # €
    end

    return (; BalanceHH, PeakPower, Totalcosts)
end

# Gurobi environment: created at the first Gurobi solve of a session, not at precompile time
const GRB_ENV = Ref{Union{Nothing, Gurobi.Env}}(nothing)

function gurobi_env()
    GRB_ENV[] === nothing && (GRB_ENV[] = Gurobi.Env(output_flag = 0))   # output_flag: no licence banner
    return GRB_ENV[]
end

# Set solver with its attributes; barrier + crossover gives a vertex solution
function set_solver(solver::Symbol)
    if solver == :HiGHS
        return optimizer_with_attributes(
            HiGHS.Optimizer,
            "solver"         => "ipx",
            "run_crossover"  => "on",
        )
    elseif solver == :Gurobi
        return optimizer_with_attributes(
            () -> Gurobi.Optimizer(gurobi_env()),
            "OutputFlag"     => 0,
            "BarHomogeneous" => 1,
            "Crossover"      => 1,
            "Method"         => 2,
            "DualReductions" => 0,
        )
    else
        error("Unknown solver: $solver. Valid options are :HiGHS, :Gurobi.")
    end
end

# Build the JuMP model of one house (keywords: see makeparameters)
function makemodel(load_profile, fuse_size, area::Symbol, cfg; kwargs...)
    model = Model(set_solver(cfg.solver.name))
    set_silent(model)

    params      = makeparameters(load_profile, fuse_size, area, cfg; kwargs...)
    vars        = makevariables(model, params)
    constraints = makeconstraints(model, vars, params)

    @objective(model, Min, vars.TotCost)

    return model, params, vars, constraints
end