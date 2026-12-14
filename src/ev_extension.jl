# --- Main functions ---
# Define EV parameters: battery size, home share, driving demand and logged charging (shifted by whole weeks), charger data
function makeparameters_EV(core, evdata, evcfg, ev_ids::Vector{Symbol}; ev_shifts = Dict{Symbol, Int}())
    (; TIME) = core
    (; battery_cap, homeshare, tripenergy, chargeenergy) = evdata                           # kWh, -, kWh/15-min, kWh/15-min
    (; charger_power, public_charger_power, cost_public_charge, eta_charge) = evcfg         # kW, kW, €/MWh, –

    # Per-EV Dicts keyed by EV id; each series is indexed by t in TIME
    EV               = ev_ids
    shift(ev)        = get(ev_shifts, ev, 0) * WEEK_STEPS                                   # circular shift by whole weeks (keeps weekdays)
    series(x, ev)    = AxisArray(circshift([x[t, ev] for t in TIME], shift(ev)), TIME)      # shifted within TIME, as in MANORS_powertariff.jl
    sizeEV           = Dict(ev => battery_cap[ev] for ev in EV)
    home             = Dict(ev => series(homeshare, ev)    for ev in EV)
    driving_demandEV = Dict(ev => series(tripenergy, ev)   for ev in EV)
    logged_chargeEV  = Dict(ev => series(chargeenergy, ev) ./ eta_charge for ev in EV)    # kWh/15-min from the grid (logged in-car ÷ η)

    return (; EV, sizeEV, home, driving_demandEV, logged_chargeEV,
              charger_power, public_charger_power, cost_public_charge, 
              eta_chargeEV = eta_charge)
end

# Define decision variables for EV charging (home and public) and state of charge
function makevariables_EV(model, params)
    (; TIME, EV, sizeEV) = params
    @variables model begin
        0 <= ChargeEV[t in TIME, ev in EV]                  # kWh/15-min, grid side
        0 <= PublicChargeEV[t in TIME, ev in EV]            # kWh/15-min, grid side
        0 <= SocEV[t in TIME, ev in EV] <= sizeEV[ev]       # kWh
    end
    return (; ChargeEV, PublicChargeEV, SocEV)
end

# Define constraints for EV charging (home and public) and state of charge
function makeconstraints_EV!(model, vars, params)
    (; TIME, EV, home, driving_demandEV, charger_power, public_charger_power, eta_chargeEV) = params
    (; ChargeEV, PublicChargeEV, SocEV) = vars

    @constraints model begin
        BalanceEV[t in TIME, ev in EV],
            SocEV[t == TIME[end] ? TIME[1] : t+1, ev] ==
                SocEV[t, ev] + ChargeEV[t, ev] * eta_chargeEV + PublicChargeEV[t, ev] * eta_chargeEV - driving_demandEV[ev][t]      # kWh

        # Home charging only during the share of the step the EV is at home
        LimitChargeEV[t in TIME, ev in EV],
            ChargeEV[t, ev] <= charger_power / 4 * home[ev][t]                          # kWh/15-min

        # One charger per house, shared by all EVs
        LimitChargeHouse[t in TIME],
            sum(ChargeEV[t, ev] for ev in EV) <= charger_power / 4                      # kWh/15-min

        # Public charging only during the share of the step the EV is away
        LimitPublicChargeEV[t in TIME, ev in EV],
            PublicChargeEV[t, ev] <= public_charger_power / 4 * (1 - home[ev][t])       # kWh/15-min
    end

    return (; BalanceEV, LimitChargeEV, LimitChargeHouse, LimitPublicChargeEV)
end

# EV home charging adds to the household demand
function add_EV_balance_terms!(Demand, Supply, vars, params)
    (; ChargeEV) = vars
    for t in params.TIME, ev in params.EV
        add_to_expression!(Demand[t], ChargeEV[t, ev])                     # kWh/15-min
    end
end

# Public charging cost (€); cost_public_charge in €/MWh incl. VAT
function add_EV_cost_terms!(cost_terms, model, vars, params)
    (; PublicChargeEV) = vars
    (; TIME, EV, cost_public_charge) = params
    push!(cost_terms, @expression(model, sum(PublicChargeEV[t, ev] * cost_public_charge for t in TIME, ev in EV) * kWh_to_MWh))
end