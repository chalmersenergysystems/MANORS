# MANORS

**MANORS** (Model Architecture for Netload Optimisation in Residential Systems) is a modular optimization framework for household electricity costs, used to study how different grid/network tariff designs and technologies affect residential electricity bills and demand-side behavior across the four Swedish bidding areas (SE1-SE4).

## Description

MANORS minimizes the electricity cost of each household over the chosen horizon, at 15-minute resolution and with perfect foresight. It is a Julia package built on JuMP, solved with Gurobi or HiGHS.

The model has a shared structure (`makeparameters_shared`, `makeparameters`, `makevariables`, `makeconstraints`, `makemodel`, `runmodel`). `makeparameters_shared` holds the parameters that are the same for every house of an area (horizon, power tariff, prices); `makeparameters` adds those of one house. The house core is always on: household load, grid purchase, grid export (when possible), main fuse limit, energy balance, electricity cost and a monthly power tariff. Extensions add their own parameters, variables, constraints, energy-balance terms and cost terms on top of the core. The current extension is EV charging (1 or 2 EVs per household, home and public charging, optionally V2G). Export (`Sell`) exists only when something can supply it (currently V2G); it earns the spot price plus the area's feed-in compensation, without VAT.

With the collective power tariff, all houses of an area are built into one model (`makemodel_collective`). Each house keeps its own constraints and costs but has no peak of its own; the power tariff applies to the monthly peak of the houses' summed purchase (the coincident peak; gross: exports do not lower it).

The scripts used for the arXiv preprint are kept in [`src/Articles`](src/Articles), with their own [README](src/Articles/README.md).

## Repository structure

```
Project.toml, Manifest.toml   package definition and exact package versions
src/
├── MANORS.jl                 package module
├── main_inputdata.jl         paths, constants and input readers (prices, load profiles, tariff table)
├── main_model.jl             configuration loader, house core and collective model (parameters, variables, constraints, model)
├── house_selection.jl        candidate and final house selections, with the EVs of each house
├── main_run.jl               runmodel: runs every house (collective: one model per area), writes the results and config.toml
├── ev_inputdata.jl           EV input data
├── ev_extension.jl           EV extension: home and public charging, V2G discharging, state of charge
├── postprocess.jl            aggregates, peaks, tariff comparison and area averages of a run
├── configs/                  default.toml (every key with its default), test.toml, scenarios/
├── scripts/build_tariffs.jl  builds the per-kWh tariff table (not part of the package)
├── Articles/                 scripts of the arXiv preprint (tag arxiv-v1), not part of the package
├── MANORS_*.jl, inputdata.jl earlier versions, kept for reference
└── plot_profiles.py          plotting of result profiles
```

## Installation

Requirements: Julia 1.13 and a solver. [HiGHS](https://highs.dev/) is open source and installed with the package. [Gurobi](https://www.gurobi.com/) requires a separate license.

From the repository root:

```julia
] activate .
] instantiate
```

## Configuration

Runs are configured with TOML files in `src/configs/`:

* `default.toml` lists every key with its default value and unit, in the tables `[run]`, `[data]`, `[solver]`, `[tariff]` and `[ev]`.
* Override files hold only the keys that change, e.g. `test.toml` (January only), `scenarios/{no,daytime,allhours,collective}-tariff.toml` (power tariff), `scenarios/2ev.toml` (2 EVs per house) and `scenarios/v2g{,-wear,-dep,-lim}.toml` (V2G without limits, with the wear cost, the departure floor or both).
* `runmodel` merges the files in order (later files win) and rejects unknown keys and wrong types.
* The merged configuration is saved as `config.toml` in every output folder. A run stops if its output folder holds results of a different configuration.

The default solver is Gurobi. Without a Gurobi license, set `name = "HiGHS"` in `[solver]` of an override file.

Main settings:

| Key | Meaning |
|---|---|
| `[data] price_year`, `area` | NordPool price year (2021–2024) and bidding area (`SE1`…`SE4` or `all`) |
| `[data] input_dir`, `houses_file` | subfolder of `Input/` with all inputs of the run (`""` = `Input/`) and its house load profile file |
| `[data] price_calendar` | `synth`: prices mapped to the synthetic 2023 calendar; `raw`: hourly rows of the price file ×4, in file order |
| `[tariff] power`, `power_value` | power tariff on the monthly peak: `none`, `daytime` (07–20), `allhours` or `collective` (peak of the summed purchase of all houses of an area, all hours), in €/kW/month |
| `[tariff] kwh_charges`, `vat`, `tariff_year` | per-kWh transfer fee and energy tax of the area, VAT factor on purchases, tariff year |
| `[ev] n` | EVs per household: 0, 1 or 2 |
| `[ev] v2g` | V2G: the EVs discharge into the house when at home, sharing the home charger; surplus is exported (`Sell`). Discharging efficiency = `eta_charge`. Use with `kwh_charges = true`: without per-kWh charges the model can buy and resell in the same step |
| `[ev] degradation`, `battery_cost`, `n_cycles`, `soh_eol` | `cycle` (needs `v2g = true`): wear cost on V2G discharge, `battery_cost · (1 − soh_eol) / (n_cycles · eta_charge)` €/kWh discharged; battery pack cost in €/kWh, full cycles to end of life, state of health at end of life |
| `[ev] soc_departure` | minimum state of charge at each trip start (first step of a driving block), as a share of the battery size; `0` = no floor |

## Running

```julia
using MANORS
make_house_selection(n_houses = 1000)                   # once per seed ([run] random_seed, default 18): candidate houses, each with 2 EVs
runmodel("scenarios/2ev.toml")                          # first run: full year, 2 EVs, fixes the house selection
# then any run, e.g.:
runmodel("scenarios/daytime-tariff.toml")               # 1 EV per house (default), daytime power tariff
runmodel("scenarios/daytime-tariff.toml", "scenarios/2ev.toml")   # 2 EVs, daytime power tariff
runmodel("scenarios/collective-tariff.toml")            # collective power tariff: one model per area (needs the final selection)
runmodel("scenarios/v2g-lim.toml")                      # V2G with the wear cost and the departure floor, per-kWh charges and VAT
runmodel("test.toml")                                   # January only, for tests
```

The runs of the article at tag `evtariff-ssrn` (188 houses, 1 EV each) have their own inputs in `Input/evtariff-ssrn/` and the config file `evtariff-ssrn.toml`:

```julia
runmodel("evtariff-ssrn.toml", "scenarios/daytime-tariff.toml"; root = joinpath(MANORS.OUTPUT_PATH, "evtariff-ssrn"))
```

Config files are combined in the order given; each adds its keys to `default.toml`.

House selection:

* `make_house_selection` writes `Input/house_selection/house_selection_seed<seed>.csv`: the candidate houses in the order of the house pool (`Input/house_pool/house_pool_v2.csv`), each with two different EVs. If there are fewer EV profiles than needed, they are reused with a whole-week time shift (0, +1, -1, +2, -2 weeks, ...).
* The first full-year 2-EV run goes through the candidates in order and keeps the first `n_houses` that solve. The power tariff does not affect which houses solve, so any tariff can be used for this run; its results are saved as usual. It saves the selection as `Input/house_selection/house_selection_seed<seed>_final.csv`, used by all later runs, so every run lists the same houses in the same order. 1-EV runs use the first EV of each house.

## Input

`Input/` is not distributed with the repository. Place it at the repository root; all paths are resolved from the package location. The package reads, from `Input/` or from the subfolder set by `[data] input_dir`:

| Path in `Input/` | Content |
|---|---|
| `supersecret_elprice<year>.csv` | NordPool hourly spot prices SE1–SE4 (€/MWh), see `price_calendar` |
| `all_fuse_safe_houses_v2.csv` (`houses_file`) | household load profiles (kWh/15-min, one column per house) |
| `facility.csv` | contracted main fuse size per house |
| `house_pool/house_pool_v2.csv` | ordered pool of candidate houses |
| `house_selection/` | candidate and final house selections per seed |
| `ev_data/` | `homeshare.csv`, `tripenergy.csv`, `chargeenergy.csv` (one column per EV, 15-min steps) and `ID_Category_List_EP.csv` (nominal battery capacity); without it, `battery_cap.csv` (`id`, `capacity_kWh`) |
| `tariffs/tariffs_<year>.csv` | per-kWh transfer fee, energy tax and feed-in compensation per area (€/MWh excl. VAT), needed with `kwh_charges = true` or `v2g = true` |

The tariff table is built from the tariff record `Input/tariffs/tariff_record_2026.xlsx`, from the repository project:

```julia
include("src/scripts/build_tariffs.jl")
build_tariffs(2026)
```

## Output

Each run writes one CSV per household to

`Output/Seed<seed>/AllRuns/Seed<seed>_<area>_Tariff<k>[_1EV|_2EV][_V2G][_wear|_dep|_lim][_PT<value>][_P<year>]/MANORS_<area>_<profile>[_EV_<ev ids>]_Tariff<k>.csv`

with `k` = 0 (no power tariff), 1 (daytime), 2 (all hours) or 3 (collective), `_V2G` with V2G, `_wear` with the V2G wear cost, `_dep` with the departure floor, `_lim` with both, `_PT<value>` if `power_value` differs from 7.4 €/kW/month and `_P<year>` if `price_year` differs from 2024. The folder also holds `config.toml`. With the collective tariff, the house CSVs have the same columns; the total cost and the monthly peaks of the area (`PeakGroup`, kW) are only in the value returned by `runmodel`, under the key `(area, :collective)`.

| Column | Description |
|---|---|
| `time` | time step (15-min, 1:35040 over a year) |
| `load` | household load (kWh/15-min) |
| `buy` | electricity bought from the grid (kWh/15-min) |
| `baseline` | household load + logged EV charging (kWh/15-min) |
| `optimized` | netload: purchase minus export, `buy − sell` (kWh/15-min); equals `buy` without export, negative when the house exports |
| `demand_ev` | EV driving energy (kWh/15-min) |
| `logged_ev` | logged EV charging, as energy drawn from the grid (kWh/15-min) |
| `charge_ev` | optimized home charging, into the battery (kWh/15-min) |
| `public_charge_ev` | optimized public charging, into the battery (kWh/15-min) |
| `soc_ev` | EV battery state of charge (kWh) |
| `sell` | electricity sold to the grid (kWh/15-min); only when export is possible |
| `discharge_ev` | V2G discharging, out of the battery (kWh/15-min); only with V2G |

Without EVs, only the first five columns are written. With 2 EVs, the EV columns are written per EV with suffixes `_1` and `_2`. With V2G, `sell` and `discharge_ev` follow the EV columns. A reused, time-shifted EV appears in file names with its shift, e.g. `b32w+1`.

## Post-processing

The run set by the config files is aggregated per area, with the houses in the order of the final selection:

```julia
collect_results("scenarios/daytime-tariff.toml")      # Output/Seed<seed>/Aggregates/Seed<seed>_Tariff<k>[_1EV|_2EV][_V2G][_wear|_dep|_lim]/
find_peaks("scenarios/daytime-tariff.toml")           # monthly peaks and dips (kW) → Output/Seed<seed>/Summary/
compare_tariffs("scenarios/daytime-tariff.toml")      # monthly peak of all houses per power tariff → Summary/
average_over_areas("scenarios/daytime-tariff.toml")   # unweighted average of the four areas → Summary/
```

`collect_results` writes `<area>_aggregates_<metric>.csv` (one column per house, `x1`, `x2`, …, and their `sum`) and
`<area>_ev_mapping.csv` (house and EVs of each column). The metrics are `houseload`, `baseline`, `optimized` (netload), `buy_el`, `sell_el`, `logged`, `driving`, `charge`, `public_charge` and `discharge` (V2G); a metric whose column a run does not write (e.g. `sell_el` without V2G) is all zeros. With 2 EVs, the EV metrics are summed over both EVs. `find_peaks` reports the dip as the largest export.
`metrics = ["houseload", "baseline", "optimized"]` writes only the aggregates REGAL reads.
