# MANORS

**MANORS** (Model Architecture for Netload Optimisation in Residential Systems) is a modular optimization framework for household electricity costs, used to study how different grid/network tariff designs and technologies affect residential electricity bills and demand-side behavior across the four Swedish bidding areas (SE1-SE4).

## Description

MANORS is built around a shared optimization architecture (`makeparameters()`, `makevariables()`, `makeconstraints()`, `makemodel()`, `runmodel()`) that minimizes a household's (or a group of households') total annual electricity cost. Individual technology modules and tariff designs can be added, swapped, or removed on top of this shared core without changing its overall structure.

The two model versions currently implemented in this framework both focus on **EV charging**: they minimize electricity purchase cost (based on hourly area spot prices), public EV charging cost, and a monthly power tariff, subject to a main fuse limit, an EV battery state-of-charge balance, and EV home/away availability profiles. Other technology modules — such as the earlier PV generation + home battery (BESS) variant kept in [MANORS_loop.jl](src/MANORS_loop.jl)/[MANORS_multithread.jl](src/MANORS_multithread.jl) — are examples of the kind of add-on modules the framework is designed to accommodate.

Input data (load profiles, facility/fuse metadata, EV mobility and charging data, and electricity prices) is read from `Input/`, and results are written as CSV files to `Output/`. EV data is in `Input/ev_data/`: `homeshare.csv`, `tripenergy.csv` and `chargeenergy.csv` (one column per EV, 15-min steps; all EVs in these files are used) and `ID_Category_List_EP.csv` (nominal battery capacity; an EV without one gets the mean of the others).

The following are the main scripts, found in [`src`](src):

+ article scripts ([`src/Articles`](src/Articles)), as used for the arXiv preprint (exact submitted state: tag `arxiv-v1`, `git checkout arxiv-v1`):
    + shared input data loader ([inputdata.jl](src/Articles/inputdata.jl)) — reads prices, load profiles, facility/fuse metadata and EV data, and defines shared constants (`RANDOM_SEED`, `MONTH_TIMESTEPS`, `FUSE_TO_POWER_FACTOR`, `kWh_to_MWh`, ...)
    + shared house and EV selection ([house_selection.jl](src/Articles/house_selection.jl))
    + individual power tariff model ([MANORS_powertariff.jl](src/Articles/MANORS_powertariff.jl))
    + collective power tariff model ([MANORS_collectivetariff.jl](src/Articles/MANORS_collectivetariff.jl))
    + results post-processing ([postprocess.jl](src/Articles/postprocess.jl))
+ plotting script ([plot_profiles.py](src/plot_profiles.py))
+ earlier versions of the framework ([MANORS_singlerun.jl](src/MANORS_singlerun.jl), [MANORS_loop.jl](src/MANORS_loop.jl), [MANORS_multithread.jl](src/MANORS_multithread.jl)), with their input loader ([inputdata.jl](src/inputdata.jl))


## Model configurations

This repository currently centers around two configurations built on the shared framework, differing in how the power tariff is applied. As the framework grows, further configurations may add or remove technology modules (e.g. PV, home batteries) alongside or instead of EV charging.

### Individual power tariff ([MANORS_powertariff.jl](src/Articles/MANORS_powertariff.jl))

Each household is optimized **independently**, one at a time, with its own EV(s) assigned to it (1 or 2 per household). Households and EVs come from one shared selection ([house_selection.jl](src/Articles/house_selection.jl)), so that all runs (tariffs, areas, 1 or 2 EVs) use the same households in the same order, and a household with 2 EVs keeps the EV it has in the 1-EV runs as its first EV:

* `make_house_selection(n_houses=...)` writes `Input/house_selection_seed<seed>.csv`: the candidate households in the order of `Input/house_pool/house_pool_v2.csv`, each with two different EVs. The pool (made by `Input/house_pool/pool.py`) holds the quality-checked single-family houses, ordered so that any first part has the national share (20%, Energimyndigheten småhus statistics 2024) of houses without electric heating, judged from the measured winter increase of the load. With `pool=nothing`, all households with a known fuse size are used in a random (seeded) order. If there are fewer EV profiles than needed, they are reused with a whole-week time shift (0, +1, -1, +2, -2 weeks, ...), so a reused car charges on other days.
* The first 2-EV run goes through this list and keeps the first `n_houses` households that solve; they are saved as `Input/house_selection_seed<seed>_final.csv` and used by all later runs (1-EV runs use each household's first EV). Households of all fuse sizes, also 16A, get 2 EVs.

* Main fuse limit (`maxpower`) is based on the household's own contracted fuse size.
* One home charger per household (`charger_power`, 11 kW): with 2 EVs, the cars share it (split the power or take turns).
* A monthly peak (`Peak[m]`) is tracked per household and penalized with a power tariff, `power_tariff`, with three selectable options:
    * `0` — No Tariff: no additional cost.
    * `1` — Daytime Tariff: only applies to peaks occurring 7 am-8 pm.
    * `2` — All Hours Tariff: applies to peaks at any hour.
* Results are written per household + assigned EV to `Output/Seed<seed>/AllRuns/Seed<seed>_<area>_Tariff<tariff>/`.

### Collective power tariff ([MANORS_collectivetariff.jl](src/Articles/MANORS_collectivetariff.jl))

All households in the selected area are optimized **jointly**, in a single model.

* Each household still has its own load, fuse-based connection limit, and EV, but the monthly peak (`Peak[m]`) is driven by the **sum** of all households' simultaneous purchased power.
* Only the "All Hours" collective power tariff is currently implemented (`Tariff3`).
* Because all households are solved together, this version is far more computationally demanding (one large model per area, instead of many small ones) — diagnostics for build/solve time and model size are printed during `makemodel()`.
* Results are written per household to `Output/Seed<seed>/AllRuns/Seed<seed>_<area>_Tariff3/`.

## Usage

> **Note:** the scripts in `src/Articles` and the earlier versions in `src` are not part of the `MANORS` package (`Project.toml`) and use packages it does not list (`PrettyTables`, `JSON3`, `AxisArrays`). Install those into your global Julia environment (below) before including the scripts.
>
> Input data (`Input/`) and results (`Output/`) are not distributed with the repository (see `.gitignore`). Simply place your own `Input/` and `Output/` folders at the repository root — all scripts resolve these paths relative to their own location (via `@__DIR__`), so no manual configuration or hardcoded paths are needed regardless of where the repo is cloned.
>
> [Gurobi](https://www.gurobi.com/) requires a separate commercial license — `HiGHS` works out of the box without one.

### Requirements

* Julia (tested with recent 1.x releases)
* [HiGHS](https://highs.dev/) (open-source, bundled via the `HiGHS.jl` package) and/or [Gurobi](https://www.gurobi.com/) (requires a license)
* Julia packages: `JuMP`, `HiGHS`, `Gurobi`, `CSV`, `DataFrames`, `PrettyTables`, `JSON3`, `Random`, `Dates`, `XLSX`, `AxisArrays`

Install them from the Julia REPL, e.g.:

```julia
using Pkg
Pkg.add(["JuMP", "HiGHS", "Gurobi", "CSV", "DataFrames", "PrettyTables", "JSON3", "XLSX", "AxisArrays"])
```

### Running a model

Navigate to the repository root and include the desired script, then call `runmodel()`:

```julia
cd("path/to/MANORS")

include("src/Articles/MANORS_powertariff.jl")
make_house_selection(n_houses=1000)    # once: candidate households and EVs (individual power tariff version)
runmodel()                              # first run: 2 EVs (fixes the households), then any other run
```

or for the collective version:

```julia
include("src/Articles/MANORS_collectivetariff.jl")
runmodel()
```

`runmodel()` interactively prompts for:

1. **Solver** — `HiGHS` or `Gurobi`
2. **Area** — `SE1`, `SE2`, `SE3`, `SE4`, or `all`
3. **Tariff option** (individual power tariff version only) — `0` (No Tariff), `1` (Daytime Tariff), or `2` (All Hours Tariff)
4. **Number of EVs per household** (individual power tariff version only) — `1` or `2`

### Output

Each run produces one CSV file per household (and its assigned EV), named `MANORS_<area>_<profile>_EV_<ev_id>_Tariff<tariff>.csv`, with columns:

| Column              | Description                                                 |
|---------------------|-------------------------------------------------------------|
| `time`              | Timestep index (15-min resolution, 1:35040 over a year)     |
| `load`              | Household baseline load (kWh/15-min)                        |
| `buy`               | Total power purchased from the grid (kWh/15-min)            |
| `baseline`          | Household load + originally logged EV charging (kWh/15-min) |
| `optimized`         | Household optimized netload (kWh/15-min)                    |
| `demand_ev`         | EV driving energy demand (kWh/15-min)                       |
| `logged_ev`         | Originally logged EV charging profile (kWh/15-min)          |
| `charge_ev`         | Optimized home EV charging (kWh/15-min)                     |
| `public_charge_ev`  | Optimized public EV charging (kWh/15-min)                   |
| `soc_ev`            | EV battery state of charge (kWh)                            |

With 2 EVs per household (individual power tariff version), the five EV columns are written per EV with suffixes `_1` and `_2` (e.g. `charge_ev_1`, `charge_ev_2`), `baseline` includes the logged charging of both EVs, the file name lists both EVs (`EV_<ev_1>_<ev_2>`) and the output folder gets a `_2EV` suffix (`Seed<seed>_<area>_Tariff<tariff>_2EV`). A reused, time-shifted EV appears in file names with its shift, e.g. `b32w+1`.

Files are saved under `Output/Seed<seed>/AllRuns/Seed<seed>_<area>_Tariff<tariff>/` (individual power tariff, `tariff` = 0/1/2) or `Output/Seed<seed>/AllRuns/Seed<seed>_<area>_Tariff3/` (collective power tariff) — see [Post-processing](#post-processing) below to aggregate and visualize results.

### Post-processing

[postprocess.jl](src/Articles/postprocess.jl) aggregates the per-household CSVs written by the two tariff models above. Run in this order:

1. `build_netload_profiles(seed)` — adds an `optimized` (net grid draw) column to every raw per-household run CSV.
2. `collect_results(seed, tariff, area; n_ev=1)`, or interactively `collect_results()` — aggregates all households in an area into per-metric wide CSVs (one column per household), written to `Output/Seed<seed>/Aggregates/Seed<seed>_Tariff<tariff>/` (`n_ev=2`: the 2-EV runs, folders with suffix `_2EV`; `metrics=["houseload", "baseline", "optimized"]` writes only the aggregates REGAL reads, each ~170 MB for 1,000 houses). With a final household selection, the columns follow its order (the same households in the same order for every tariff, area and number of EVs), and `<area>_ev_mapping.csv` gives the household and EV(s) of each column.
3. `find_peaks()` — cross-seed summary of monthly peak (import) and dip (export) power per area/household, written to `Output/Aggregates/Summary/`.
4. `compare_tariffs_monthly()` — compact monthly peak/dip comparison across all 4 tariff options (No/Daytime/All Hours/Collective Tariff).
5. `average_areas(seed, tariff)` — averages a seed's per-area aggregates (SE1-SE4) into a single Sweden-wide series.

> **Note:** `load_profiles()` and `build_profiles()`, in the same file, are obsolete leftovers from an earlier PV + home battery (BESS) model variant ([MANORS_loop.jl](src/MANORS_loop.jl) / [MANORS_multithread.jl](src/MANORS_multithread.jl)) and are unrelated to the two tariff models above; they are kept only for reference.

Use [plot_profiles.py](src/plot_profiles.py) to visualize the resulting profiles.
