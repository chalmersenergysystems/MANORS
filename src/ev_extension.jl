# --- Main functions ---
# Define EV parameters: battery size, home share, driving demand and logged charging (shifted by whole weeks), charger data, V2G mode
function makeparameters_EV(core, evdata, evcfg, ev_ids::Vector{Symbol}; ev_shifts = Dict{Symbol, Int}())
    (; TIME) = core
    (; battery_cap, homeshare, tripenergy, chargeenergy) = evdata                   # kWh, -, kWh/15-min, kWh/15-min
    (; charger_power, public_charger_power, cost_public_charge,                     # kW, kW, €/MWh
       eta_charge, battery_cost, n_cycles, soh_eol,                                 # –, €/kWh, –, –
       v2g, degradation, soc_departure) = evcfg                                     # Bool, Symbol, –

    # Per-EV Dicts keyed by EV id; each series is indexed by t in TIME
    EV               = ev_ids
    shift(ev)        = get(ev_shifts, ev, 0) * WEEK_STEPS                                   # circular shift by whole weeks (keeps weekdays)
    series(x, ev)    = AxisArray(circshift([x[t, ev] for t in TIME], shift(ev)), TIME)      # shifted within TIME, as in MANORS_powertariff.jl
    sizeEV           = Dict(ev => battery_cap[ev] for ev in EV)
    home             = Dict(ev => series(homeshare, ev)    for ev in EV)
    driving_demandEV = Dict(ev => series(tripenergy, ev)   for ev in EV)
    logged_chargeEV  = Dict(ev => series(chargeenergy, ev) ./ eta_charge for ev in EV)      # kWh/15-min from the grid (logged in-car ÷ η)

    # EV battery wear cost
    wear_costEV = battery_cost * (1 - soh_eol) / (n_cycles * eta_charge)                    # €/kWh discharged (grid side); battery_cost in €/kWh

    # Trip starts: driving after a step without (cyclic over TIME)
    starts(x)        = AxisArray((x .> 0) .& (circshift(x, 1) .== 0), TIME)
    departureEV      = Dict(ev => starts(collect(driving_demandEV[ev])) for ev in EV)       # Bool, trip starts

    return (; EV, sizeEV, home, driving_demandEV, logged_chargeEV,
              charger_power, public_charger_power, cost_public_charge, 
              eta_chargeEV = eta_charge, v2g, eta_dischargeEV = eta_charge,
              degradation, wear_costEV, soc_depEV = soc_departure, departureEV)
end

# Define decision variables for EV charging (home and public) and state of charge and, with V2G, discharging
function makevariables_EV(model, params)
    (; TIME, EV, sizeEV, v2g) = params
    @variables model begin
        0 <= ChargeEV[t in TIME, ev in EV]                  # kWh/15-min, grid side
        0 <= PublicChargeEV[t in TIME, ev in EV]            # kWh/15-min, grid side
        0 <= SocEV[t in TIME, ev in EV] <= sizeEV[ev]       # kWh
    end
    ev_vars = (; ChargeEV, PublicChargeEV, SocEV)
    if v2g
        @variables model begin
            0 <= DischargeEV[t in TIME, ev in EV]           # kWh/15-min, grid side
        end
        ev_vars = (; ev_vars..., DischargeEV)
    end
    return ev_vars
end

# Define constraints for EV charging (home and public), V2G discharging and state of charge
function makeconstraints_EV!(model, vars, params)
    (; TIME, EV, sizeEV, home, driving_demandEV, charger_power, public_charger_power, eta_chargeEV, eta_dischargeEV, v2g, soc_depEV, departureEV) = params
    (; ChargeEV, PublicChargeEV, SocEV) = vars
    discharge(t, ev) = v2g ? vars.DischargeEV[t, ev] : 0.0

    @constraints model begin
        BalanceEV[t in TIME, ev in EV],
            SocEV[t == TIME[end] ? TIME[1] : t+1, ev] ==
                SocEV[t, ev] + ChargeEV[t, ev] * eta_chargeEV + PublicChargeEV[t, ev] * eta_chargeEV - 
                discharge(t, ev) / eta_dischargeEV - driving_demandEV[ev][t]      # kWh

        # Home charging and V2G discharging share the charger, only during the share of the step the EV is at home
        LimitPowerEV[t in TIME, ev in EV],
            ChargeEV[t, ev] + discharge(t, ev) <= charger_power / 4 * home[ev][t]                          # kWh/15-min

        # One charger per house, shared by all EVs for both charging and discharging
        LimitChargeHouse[t in TIME],
            sum(ChargeEV[t, ev] + discharge(t, ev) for ev in EV) <= charger_power / 4                      # kWh/15-min

        # Public charging only during the share of the step the EV is away
        LimitPublicChargeEV[t in TIME, ev in EV],
            PublicChargeEV[t, ev] <= public_charger_power / 4 * (1 - home[ev][t])       # kWh/15-min

        # Departure floor: minimum SoC at each trip start; no constraints with soc_departure = 0
        SocDepartureEV[t in TIME, ev in EV; soc_depEV > 0 && departureEV[ev][t]],
            SocEV[t, ev] >= soc_depEV * sizeEV[ev]                                              # kWh
    end

    return (; BalanceEV, LimitPowerEV, LimitChargeHouse, LimitPublicChargeEV, SocDepartureEV)
end

# EV home charging adds to the household demand, V2G discharging to its supply
function add_EV_balance_terms!(Demand, Supply, vars, params)
    (; ChargeEV) = vars
    for t in params.TIME, ev in params.EV
        add_to_expression!(Demand[t], ChargeEV[t, ev])                          # kWh/15-min, grid side
        params.v2g && add_to_expression!(Supply[t], vars.DischargeEV[t, ev])    # kWh/15-min, grid side
    end
end

# Cost terms for EV public charging and V2G wear cost (if applicable)
function add_EV_cost_terms!(cost_terms, model, vars, params)
    (; PublicChargeEV) = vars
    (; TIME, EV, cost_public_charge, degradation, wear_costEV) = params
    # Public charging cost (€); cost_public_charge in €/MWh incl. VAT
    push!(cost_terms, @expression(model, sum(PublicChargeEV[t, ev] * cost_public_charge for t in TIME, ev in EV) * kWh_to_MWh))
    # Wear cost associated with V2G discharging (€); wear_costEV in €/kWh
    degradation == :cycle && push!(cost_terms, @expression(model, sum(vars.DischargeEV[t, ev] * wear_costEV for t in TIME, ev in EV)))
end
