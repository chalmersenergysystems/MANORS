# Build the per-kWh tariff table of one year from the tariff record (rules in its README sheet), for runs with kwh_charges.
using MANORS, DataFrames, XLSX, CSV

const TARIFF_RECORD = joinpath(MANORS.TARIFF_DIR, "tariff_record_2026.xlsx")

# One value per area (SE1–SE4) × dwelling (house, apt) × component (transfer, energy_tax, compensation), €/MWh excl. VAT.
# Grid rates from the recorded tariff year (2026) for every `year`; energy tax, exchange rate and high-load share h follow `year`.
function build_tariffs(year::Int)
    sheet(s) = DataFrame(XLSX.readtable(TARIFF_RECORD, s; infer_eltypes=true))
    rates, comp, geo, nat, hlh, hol, shares =
        sheet.(("dso_rates", "compensation", "geography", "national", "high_load_hours", "holidays", "contract_shares"))
    missing_year(s) = error("Sheet '$s' of $(basename(TARIFF_RECORD)) has no entry for $year: add it there first.")

    # National values and h follow the requested year
    function natval(p)
        r = nat[(nat.year .== year) .& (nat.parameter .== p), :value]
        length(r) == 1 && !ismissing(r[1]) || missing_year("national ($p)")
        return Float64(r[1])
    end
    tax_full, tax_reduction, eur_per_sek = natval("energy_tax_full"), natval("energy_tax_reduction"), natval("eur_per_sek")
    year in hlh.year || missing_year("high_load_hours")
    year in hol.year || missing_year("holidays")
    h = Float64(only(hlh[hlh.year .== year, :h]))                    # share of high-load hours
    s_tou = Dict(d => Float64(only(shares[shares.parameter .== "s_tou_$d", :value])) for d in ("house", "apt"))
    conv = 10 * eur_per_sek                                           # öre/kWh → €/MWh (1 öre/kWh = 10 SEK/MWh)

    for (s, df) in (("dso_rates", rates), ("compensation", comp))
        all(==("öre/kWh"), df.unit) || error("Sheet '$s': unit other than öre/kWh.")
    end
    issubset(unique(rates.contract_type), ("simple", "time")) || error("Sheet 'dso_rates': contract_type other than simple/time.")
    grid_years = sort(unique(vcat(rates.tariff_year, comp.tariff_year)))
    println("Tariff table $year: grid rates (dso_rates, compensation) from tariff year $(join(grid_years, ", ")); " *
            "national values, h = $h, eur_per_sek = $eur_per_sek from $year.")

    # Rule 1: drop status missing (and empty values); per DSO × area × dwelling × contract × period keep the latest valid_from
    usable(df) = df[(df.status .!= "missing") .& .!ismissing.(df.value), :]
    rates = usable(rates)
    rates = unique(sort(rates, :valid_from; by = x -> ismissing(x) ? "" : string(x), rev=true),    # empty date = oldest
                   [:dso, :elomrade, :dwelling, :contract_type, :period])
    comp = usable(comp)                                               # compensation has no valid_from column
    # Rule 2: excl. VAT (record values incl. VAT are divided by 1.25, as the README says)
    excl_vat(df) = [r.incl_vat === true ? r.value / 1.25 : Float64(r.value) for r in eachrow(df)]
    rates.v = excl_vat(rates)
    comp.v  = excl_vat(comp)

    # Rules 3–4: one value per DSO × area × dwelling (öre/kWh excl. VAT)
    transfer = Dict{Tuple{String, String, String}, Float64}()
    for g in groupby(rates, [:dso, :elomrade, :dwelling])
        dso, area, d = g.dso[1], g.elomrade[1], g.dwelling[1]
        simple, tc = g[g.contract_type .== "simple", :], g[g.contract_type .== "time", :]
        flat, default_time = nothing, false
        if nrow(tc) > 0
            hi, lo = tc[tc.period .== "high", :v], tc[tc.period .== "low", :v]
            length(hi) == 1 && length(lo) == 1 || error("Sheet 'dso_rates': $dso $area $d: time contract needs one high and one low value.")
            flat = h * hi[1] + (1 - h) * lo[1]
            default_time = all(tc.is_default .=== true)
        end
        sv = nrow(simple) == 1 ? simple.v[1] : nothing
        val = default_time                      ? flat :
              flat !== nothing && sv !== nothing ? (1 - s_tou[d]) * sv + s_tou[d] * flat :
              sv                                                        # nothing: only an opt-in time contract → no value
        val === nothing || (transfer[(dso, area, d)] = val)
    end
    # Rule 7: compensation per DSO = low-load (or single) value
    compensation = Dict{Tuple{String, String}, Float64}()
    for r in eachrow(comp)
        r.period in ("all", "low") || continue
        haskey(compensation, (r.dso, r.elomrade)) && error("Sheet 'compensation': $(r.dso) $(r.elomrade) has more than one all/low value.")
        compensation[(r.dso, r.elomrade)] = r.v
    end

    # Rule 5: weighted mean over the DSOs of an area that have a value; coverage = their share of the area's weight
    function wmean(val, w)
        have = [k for k in keys(w) if val(k) !== nothing]
        W = sum(w[k] for k in have; init=0.0)
        W > 0 || return (missing, 0.0, sort(collect(keys(w))))
        return (sum(val(k) * w[k] for k in have) / W, W / sum(values(w)), sort(setdiff(collect(keys(w)), have)))
    end

    table = DataFrame(elomrade=String[], dwelling=String[], component=String[],
                      value_eur_mwh_excl_vat=Union{Float64, Missing}[], coverage=Float64[], weight_basis=String[])
    for area in ("SE1", "SE2", "SE3", "SE4")
        gz = geo[geo.elomrade .== area, :]
        # Rule 6: energy tax with the reduced-tax share of the area
        energy_tax = tax_full - tax_reduction * sum(gz.reduced_tax_cells) / sum(gz.cells)
        for d in ("house", "apt")
            col = Symbol("dwellings_$d")
            basis = all(!ismissing, gz[!, col]) ? String(col) : "cells"
            w = Dict(r.dso => Float64(r[Symbol(basis)]) for r in eachrow(gz))
            tv, tcov, tdrop = wmean(k -> get(transfer, (k, area, d), nothing), w)
            cv, ccov, cdrop = wmean(k -> get(compensation, (k, area), nothing), w)
            push!(table, (area, d, "transfer",     tv * conv,         tcov, basis))
            push!(table, (area, d, "energy_tax",   energy_tax * conv, 1.0,  "cells"))
            push!(table, (area, d, "compensation", cv * conv,         ccov, basis))

            # Coverage report
            used = rates[(rates.elomrade .== area) .& (rates.dwelling .== d), :]
            checks = sort(unique(used[used.status .== "check", :dso]))
            spot = unique(used[.!ismissing.(used.pct_spot), :dso])
            spot_share = sum((w[k] for k in spot if haskey(w, k)); init=0.0) / sum(values(w))
            println("\n$area $d (weights: $basis)")
            println("  transfer     $(round(tv * conv, digits=2)) €/MWh, coverage $(round(tcov, digits=3))" *
                    (isempty(tdrop) ? "" : ", no value: $(join(tdrop, "; "))"))
            println("  energy_tax   $(round(energy_tax * conv, digits=2)) €/MWh")
            println("  compensation $(round(cv * conv, digits=2)) €/MWh, coverage $(round(ccov, digits=3))" *
                    (isempty(cdrop) ? "" : ", no value: $(join(cdrop, "; "))"))
            isempty(checks) || println("  rows with status check used: $(join(checks, "; "))")
            isempty(spot) || println("  pct_spot (not applied): $(length(spot)) DSOs, $(round(spot_share, digits=3)) of the weight")
        end
    end

    out = MANORS.tariff_file(year)
    mkpath(dirname(out))
    CSV.write(out, table)
    println("\nWritten: $out")
    return table
end