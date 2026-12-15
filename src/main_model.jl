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
    # Stop on unknown keys or wrong types before the value checks, which need a complete config
    isempty(errs) || error("Invalid configuration:\n  " * join(errs, "\n  "))

    nt(d) = NamedTuple(Symbol(k) => v for (k, v) in d)
    cfg = NamedTuple(Symbol(t) => nt(v) for (t, v) in merged)
    (; run, data, solver, tariff, ev) = cfg

    # Value checks (all reported at once)
    check(ok, msg) = ok || push!(errs, msg)
    check(1 <= run.first_step <= run.last_step <= 35040, "[run] need 1 <= first_step <= last_step <= 35040, got $(run.first_step), $(run.last_step)")
    check(data.price_year in 2021:2024, "[data] price_year must be between 2021 and 2024, got $(data.price_year)")
    check(data.area in ("SE1", "SE2", "SE3", "SE4", "all"), "[data] area must be SE1, SE2, SE3, SE4 or all, got \"$(data.area)\"")
    check(data.price_calendar in ("synth", "raw"), "[data] price_calendar must be synth or raw, got \"$(data.price_calendar)\"")
    check(solver.name in ("Gurobi", "HiGHS"), "[solver] name must be Gurobi or HiGHS, got \"$(solver.name)\"")
    check(tariff.power in ("none", "daytime", "allhours", "collective"), "[tariff] power must be none, daytime, allhours or collective, got \"$(tariff.power)\"")
    check(tariff.power_value >= 0, "[tariff] power_value must be >= 0 €/kW/month, got $(tariff.power_value)")
    check(tariff.vat >= 1.0, "[tariff] vat must be >= 1.0, got $(tariff.vat)")
    check(tariff.tariff_year in 2021:2027, "[tariff] tariff_year must be between 2021 and 2027, got $(tariff.tariff_year)")
    check(ev.n in 0:2, "[ev] n must be 0, 1 or 2, got $(ev.n)")
    check(0 < ev.eta_charge <= 1, "[ev] eta_charge must be in (0, 1], got $(ev.eta_charge)")
    check(ev.charger_power > 0, "[ev] charger_power must be > 0, got $(ev.charger_power)")
    check(ev.public_charger_power >= 0, "[ev] public_charger_power must be >= 0, got $(ev.public_charger_power)")
    check(ev.cost_public_charge >= 0, "[ev] cost_public_charge must be >= 0, got $(ev.cost_public_charge)")
    check(!(ev.v2g && ev.n == 0), "[ev] v2g = true needs n >= 1")
    check(ev.degradation in ("none", "cycle"), "[ev] degradation must be none or cycle, got \"$(ev.degradation)\"")
    check(!(ev.degradation == "cycle" && !ev.v2g), "[ev] degradation = cycle needs v2g = true")
    check(ev.battery_cost >= 0, "[ev] battery_cost must be >= 0 €/kWh, got $(ev.battery_cost)")
    check(ev.n_cycles > 0, "[ev] n_cycles must be > 0, got $(ev.n_cycles)")
    check(0 <= ev.soh_eol < 1, "[ev] soh_eol must be in [0, 1), got $(ev.soh_eol)")
    check(0 <= ev.soc_departure < 1, "[ev] soc_departure must be in [0, 1), got $(ev.soc_departure)")
    check(!(ev.soc_departure > 0 && ev.n == 0), "[ev] soc_departure > 0 needs n >= 1")
    # Stop on any failed value check, listing them all
    isempty(errs) || error("Invalid configuration:\n  " * join(errs, "\n  "))
    
    # Warnings for unusual but allowed configurations
    # Allowed (power_value has no effect with power = none)
    tariff.power == "none" && tariff.power_value != 7.4 &&
        @warn "[tariff] power_value = $(tariff.power_value) has no effect with power = none (results equal the plain Tariff0 run)."
    # Allowed (spot prices and tariff record cover different years), but easy to miss
    tariff.kwh_charges && tariff.tariff_year != data.price_year &&
        @warn "[tariff] tariff_year = $(tariff.tariff_year) differs from [data] price_year = $(data.price_year): " *
              "$(data.price_year) spot prices with $(tariff.tariff_year) energy tax and exchange rate."
    # Allowed, but without per-kWh charges a kWh bought at vat·spot and resold at spot + compensation earns about the compensation (F1)
    ev.v2g && !tariff.kwh_charges &&
        @warn "Sell is possible (v2g) but [tariff] kwh_charges = false: the model can buy and resell in the same step " *
              "(arbitrage up to the fuse limit). Intended runs use kwh_charges = true."

    return (; cfg..., 
            solver = (; solver..., name = Symbol(solver.name)),
            data   = (; data...,   area = Symbol(data.area)),
            tariff = (; tariff..., power = Symbol(tariff.power)),
            ev     = (; ev...,     degradation = Symbol(ev.degradation)),
            )
end

# Config as a TOML-ready Dict (Symbols back to Strings), for saving next to the outputs
config_dict(x::NamedTuple) = Dict(String(k) => config_dict(v) for (k, v) in pairs(x))
config_dict(x::Symbol)     = String(x)
config_dict(x)             = x

# --- Main functions ---
# Parameters shared by all houses of an area: horizon, power tariff and prices; every time series is indexed by step t in TIME
function makeparameters_shared(area::Symbol, cfg; inputs, tariffs = nothing)
    (; first_step, last_step) = cfg.run
    (; power, power_value, kwh_charges, vat) = cfg.tariff               # power_value: €/kW/month; vat: factor (1.0 = off)

    TIME         = first_step:last_step
    DAYTIME      = [t for t in TIME if (t - 1) % STEPS_PER_DAY in DAYTIME_STEPS]           # 07:00-19:45 of each day
    TIMESLICES   = power == :none    ? Int[]   :                        # steps that set the monthly peak
                   power == :daytime ? DAYTIME : TIME                   # allhours, collective: all steps
    power_tariff = power == :none ? 0.0 : power_value                   # €/kW/month
    house_peak   = power != :collective                                 # collective: the peak belongs to the group, not to the houses

    elprice      = AxisArray(getproperty(inputs.price, area)[TIME], TIME)          # €/MWh, spot price excl. VAT

    use_Sell = cfg.ev.v2g
    (kwh_charges || use_Sell) && tariffs === nothing && 
        error("kwh_charges = true or Sell (v2g) needs the tariff table: pass tariffs = read_tariffs(cfg).")

    # Price of a bought kWh as the household pays it: VAT on spot + per-kWh grid charges (house rates of the area)
    transfer, energy_tax = kwh_charges ? (tariffs[(area, :house, :transfer)], tariffs[(area, :house, :energy_tax)]) : (0.0, 0.0)  # €/MWh excl. VAT
    buy_price    = AxisArray([vat * (elprice[t] + transfer + energy_tax) for t in TIME], TIME)    # €/MWh incl. VAT

    # Price of a sold kWh as the household receives it: spot price + compensation (no VAT)
    compensation = use_Sell ? tariffs[(area, :house, :compensation)] : 0.0                  # €/MWh excl. VAT
    sell_price   = AxisArray([elprice[t] + compensation for t in TIME], TIME)               # €/MWh excl. VAT

    return (; TIME, TIMESLICES, power_tariff, house_peak, buy_price, use_Sell, sell_price)
end

# Parameters of one house, on top of the shared parameters of its area
function makeparameters(shared, load_profile, fuse_size, cfg;
                        inputs, evdata = nothing, ev_ids = Symbol[], ev_shifts = Dict{Symbol, Int}())
    loadHH   = inputs.profiles.loadHH[shared.TIME, load_profile]        # kWh/15-min; rows keyed by step (profile time column)
    maxpower = fuse_size * FUSE_TO_POWER_FACTOR                         # kW, fuse limit

    core = (; shared..., loadHH, maxpower, use_EV = !isempty(ev_ids))

    ev_params = core.use_EV ? makeparameters_EV(core, evdata, cfg.ev, ev_ids; ev_shifts) : NamedTuple()

    return (; core..., ev_params...)
end

# Define decision variables for buying electricity from the grid, selling to it (only if possible) and, unless collective, the house peak
function makevariables(model, params)
    (; TIME, maxpower, house_peak) = params

    @variables model begin
        TotCost                                                         # €
        0 <= Buy[t in TIME]  <= maxpower / 4 * (1 + OVERLOAD_TOL)       # kWh/15-min, fuse limit
    end
    core_vars = (; TotCost, Buy)
    if house_peak
        @variable(model, 0 <= Peak[m in MONTHS])                        # kW
        core_vars = (; core_vars..., Peak)
    end
    sell_vars = params.use_Sell ? makevariables_Sell(model, params) : NamedTuple()
    ev_vars = params.use_EV ? makevariables_EV(model, params) : NamedTuple()

    return (; core_vars..., sell_vars..., ev_vars...)
end

# Monthly peak (kW) of a load (kWh/15-min) over the tariff steps, and its cost (€);
# load: Buy of one house, or BuyGroup of a group of houses
function add_power_tariff!(cost_terms, model, Peak, load, params; base_name = "PeakPower")
    (; TIMESLICES, power_tariff) = params
    PeakPower = @constraint(model, [m in MONTHS, t in intersect(MONTH_TIMESTEPS[m], TIMESLICES)],
                            Peak[m] >= load[t] * 4, base_name = base_name)                       # kW
    push!(cost_terms, @expression(model, sum(Peak[m] * power_tariff for m in MONTHS)))           # €, power_tariff in €/kW/month
    return PeakPower
end

# --- Sell: export to the grid, only when something can supply it (V2G; later PV, BESS) ---
# Export, limited by the fuse like Buy
function makevariables_Sell(model, params)
    (; TIME, maxpower) = params
    @variable(model, 0 <= Sell[t in TIME] <= maxpower / 4 * (1 + OVERLOAD_TOL))     # kWh/15-min, fuse limit
    return (; Sell)
end

# Export adds to the household demand
function add_Sell_balance_terms!(Demand, Supply, vars, params)
    (; Sell) = vars
    for t in params.TIME
        add_to_expression!(Demand[t], Sell[t])                                      # kWh/15-min
    end
end

# Sale revenue (€, a negative cost); sell_price in €/MWh (spot + compensation, no VAT)
function add_Sell_cost_terms!(cost_terms, model, vars, params)
    (; Sell) = vars
    (; TIME, sell_price) = params
    push!(cost_terms, @expression(model, -sum(Sell[t] * sell_price[t] for t in TIME) * kWh_to_MWh))
end

# Define main constraints: household energy balance (with Sell if possible), monthly peak for power tariff (unless collective), and total cost (with sale revenue)
function makeconstraints(model, vars, params)
    (; TIME, loadHH, buy_price, house_peak) = params
    (; TotCost, Buy) = vars

    # Household energy balance; extensions add their terms with add_to_expression!
    @expression(model, Demand[t in TIME], AffExpr(loadHH[t]))                       # kWh/15-min
    @expression(model, Supply[t in TIME], 1.0 * Buy[t])                             # kWh/15-min
    params.use_Sell && add_Sell_balance_terms!(Demand, Supply, vars, params)
    params.use_EV && add_EV_balance_terms!(Demand, Supply, vars, params)

    @constraint(model, BalanceHH[t in TIME], Supply[t] == Demand[t])                # kWh/15-min

    # Sums written inside @expression: built in place (a plain sum outside a macro copies the growing expression at every term)
    cost_terms = AffExpr[
        @expression(model, sum(Buy[t] * buy_price[t] for t in TIME) * kWh_to_MWh),    # €, buy_price in €/MWh incl. VAT
    ]
    peak_constraints = house_peak ? (; PeakPower = add_power_tariff!(cost_terms, model, vars.Peak, Buy, params)) : NamedTuple()
    params.use_Sell && add_Sell_cost_terms!(cost_terms, model, vars, params)
    ev_constraints = params.use_EV ? makeconstraints_EV!(model, vars, params) : NamedTuple()
    params.use_EV && add_EV_cost_terms!(cost_terms, model, vars, params)

    @constraint(model, Totalcosts, TotCost == sum(cost_terms))

    return (; BalanceHH, peak_constraints..., Totalcosts, ev_constraints...)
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

# Build one house into `model`, without an objective (keywords: see makeparameters)
function makehouse!(model, shared, load_profile, fuse_size, cfg; kwargs...)
    params      = makeparameters(shared, load_profile, fuse_size, cfg; kwargs...)
    vars        = makevariables(model, params)
    constraints = makeconstraints(model, vars, params)
    return params, vars, constraints
end

# Build the JuMP model of one house (shared: makeparameters_shared; keywords: see makeparameters)
function makemodel(shared, load_profile, fuse_size, cfg; kwargs...)
    shared.house_peak || error("power = collective: build the houses with makemodel_collective.")
    model = Model(set_solver(cfg.solver.name))
    set_silent(model)

    params, vars, constraints = makehouse!(model, shared, load_profile, fuse_size, cfg; kwargs...)

    @objective(model, Min, vars.TotCost)

    return model, params, vars, constraints
end

# Build a group of houses into one model, with the power tariff on their summed Buy (collective tariff):
# every house keeps its own constraints and costs, without a peak of its own; the group adds
# PeakGroup[m] >= 4 * sum_h Buy_h[t] for all t in month m, i.e. the coincident peak, priced at power_value.
# shared: makeparameters_shared (power = collective); houses: [(; load_profile, fuse_size, ev_ids, ev_shifts), ...];
# kwargs shared by all houses (inputs, evdata)
function makemodel_collective(shared, houses, cfg; kwargs...)
    shared.house_peak && error("makemodel_collective needs power = collective, got $(cfg.tariff.power).")
    model = Model(set_solver(cfg.solver.name))
    set_silent(model)

    members = map(houses) do h
        params, vars, constraints = makehouse!(model, shared, h.load_profile, h.fuse_size, cfg;
                                               ev_ids = h.ev_ids, ev_shifts = h.ev_shifts, kwargs...)
        # Names are per house: free them for the next house (vars and constraints keep the references)
        foreach(name -> unregister(model, name), collect(keys(object_dictionary(model))))
        (; h.load_profile, params, vars, constraints)
    end

    @variable(model, 0 <= PeakGroup[m in MONTHS])                                                 # kW
    @expression(model, BuyGroup[t in shared.TIME], sum(h.vars.Buy[t] for h in members))           # kWh/15-min
    cost_terms = AffExpr[@expression(model, sum(h.vars.TotCost for h in members))]                # €, house costs without peak
    PeakPowerGroup = add_power_tariff!(cost_terms, model, PeakGroup, BuyGroup, shared; base_name = "PeakPowerGroup")

    @objective(model, Min, sum(cost_terms))

    return model, members, (; PeakGroup, BuyGroup, PeakPowerGroup)
end