# Article scripts

These scripts produced the results of the arXiv preprint. The exact submitted state is the tag `arxiv-v1` (`git checkout arxiv-v1`). Since then, only paths and comments were changed: the scripts moved to `src/Articles/` and write to `Output/Articles/`, and they read the house selections from `Input/house_selection/old_seed<seed>/`.

The scripts are not part of the `MANORS` package (`Project.toml` at the repository root) and are not developed further. On the same inputs, the package gives the same results as the individual power tariff model.

## Files

| File | Content |
|---|---|
| [inputdata.jl](inputdata.jl) | input loader: prices, load profiles, fuse sizes, EV data; shared constants (`RANDOM_SEED`, `MONTH_TIMESTEPS`, `FUSE_TO_POWER_FACTOR`, `kWh_to_MWh`, ...) |
| [house_selection.jl](house_selection.jl) | shared house and EV selection |
| [MANORS_powertariff.jl](MANORS_powertariff.jl) | individual power tariff model |
| [MANORS_collectivetariff.jl](MANORS_collectivetariff.jl) | collective power tariff model |
| [postprocess.jl](postprocess.jl) | aggregation of the results |

## Requirements

The scripts use packages that the `MANORS` package does not list. Install them into your global Julia environment:

```julia
using Pkg
Pkg.add(["JuMP", "HiGHS", "Gurobi", "CSV", "DataFrames", "PrettyTables", "JSON3", "XLSX", "AxisArrays"])
```

[Gurobi](https://www.gurobi.com/) requires a separate license; `HiGHS` works without one.

## Input and output

`Input/` and `Output/` are not distributed with the repository and are placed at the repository root. The scripts read:

* `Input/supersecret_elprice2024.csv`, `Input/all_fuse_safe_houses_v2.csv`, `Input/facility.csv`, `Input/ev_data/`
* `Input/house_pool/house_pool_v2.csv` (house pool) and `Input/house_selection/old_seed<seed>/` (house selections)

They write to `Output/Articles/`:

```
Output/Articles/
├── Seed<seed>/
│   ├── AllRuns/Seed<seed>_<area>_Tariff<tariff>[_2EV]/   one CSV per household
│   └── Aggregates/
│       ├── Seed<seed>_Tariff<tariff>[_2EV]/               aggregates per area, monthly peaks and dips
│       └── Summary_temp/                                  area averages (average_areas)
└── Aggregates/Summary/                                    cross-seed summaries (find_peaks, compare_tariffs_monthly)
```

## Model configurations

### Individual power tariff ([MANORS_powertariff.jl](MANORS_powertariff.jl))

Each household is optimized independently, with its own EV(s) (1 or 2 per household). Households and EVs come from one shared selection ([house_selection.jl](house_selection.jl)), so that all runs (tariffs, areas, 1 or 2 EVs) use the same households in the same order. A household with 2 EVs keeps the EV it has in the 1-EV runs as its first EV.

* `make_house_selection(n_houses=...)` writes `Input/house_selection/old_seed<seed>/house_selection_seed<seed>.csv`: the candidate households in the order of the house pool, each with two different EVs. The pool (made by `Input/house_pool/pool.py`) holds the quality-checked single-family houses, ordered so that any first part has the national share (20%, Energimyndigheten småhus statistics 2024) of houses without electric heating, judged from the measured winter increase of the load. With `pool=nothing`, all households with a known fuse size are used in a random (seeded) order. If there are fewer EV profiles than needed, they are reused with a whole-week time shift (0, +1, -1, +2, -2 weeks, ...), so a reused car charges on other days.
* The first 2-EV run goes through this list and keeps the first `n_houses` households that solve. They are saved as `Input/house_selection/old_seed<seed>/house_selection_seed<seed>_final.csv` and used by all later runs (1-EV runs use each household's first EV). Households of all fuse sizes, also 16 A, get 2 EVs.
* The main fuse limit (`maxpower`) is based on the household's own contracted fuse size.
* One home charger per household (`charger_power`, 11 kW): with 2 EVs, the cars share it.
* A monthly peak (`Peak[m]`) is tracked per household and penalized with a power tariff (`power_tariff`, 7.4 €/kW/month), with three options:
    * `0`: no tariff
    * `1`: daytime tariff, on peaks between 7 am and 8 pm
    * `2`: all-hours tariff, on peaks at any hour

### Collective power tariff ([MANORS_collectivetariff.jl](MANORS_collectivetariff.jl))

All households in the selected area are optimized jointly, in a single model.

* Each household has its own load, fuse limit and EV, but the monthly peak (`Peak[m]`) is set by the sum of all households' simultaneous purchases.
* Only the all-hours collective tariff is implemented (`Tariff3`).
* One large model per area is far more demanding than many small ones. Build and solve times and the model size are printed during `makemodel()`.

## Usage

From the repository root:

```julia
include("src/Articles/MANORS_powertariff.jl")
make_house_selection(n_houses=1000)    # once: candidate households and EVs
runmodel()                             # first run: 2 EVs (fixes the households), then any other run
```

or for the collective version:

```julia
include("src/Articles/MANORS_collectivetariff.jl")
runmodel()
```

`runmodel()` prompts for:

1. **Solver**: `HiGHS` or `Gurobi`
2. **Area**: `SE1`, `SE2`, `SE3`, `SE4` or `all`
3. **Tariff option** (individual version only): `0`, `1` or `2`
4. **Number of EVs per household** (individual version only): `1` or `2`

## Output

One CSV per household, named `MANORS_<area>_<profile>_EV_<ev_id>_Tariff<tariff>.csv`, with the columns:

| Column | Description |
|---|---|
| `time` | time step (15-min, 1:35040 over a year) |
| `load` | household load (kWh/15-min) |
| `buy` | electricity bought from the grid (kWh/15-min) |
| `baseline` | household load + logged EV charging (kWh/15-min) |
| `optimized` | optimized net grid draw (kWh/15-min) |
| `demand_ev` | EV driving energy (kWh/15-min) |
| `logged_ev` | logged EV charging, as energy drawn from the grid (kWh/15-min) |
| `charge_ev` | optimized home charging, into the battery (kWh/15-min) |
| `public_charge_ev` | optimized public charging, into the battery (kWh/15-min) |
| `soc_ev` | EV battery state of charge (kWh) |

With 2 EVs, the five EV columns are written per EV with suffixes `_1` and `_2`, the file name lists both EVs (`EV_<ev_1>_<ev_2>`) and the folder has the suffix `_2EV`. A reused, time-shifted EV appears in file names with its shift, e.g. `b32w+1`.

## Post-processing

[postprocess.jl](postprocess.jl) aggregates the per-household CSVs of both models:

1. `collect_results(seed, tariff, area; n_ev=1)`, or interactively `collect_results()`: aggregates all households of an area into per-metric wide CSVs (one column per household) in `Output/Articles/Seed<seed>/Aggregates/Seed<seed>_Tariff<tariff>[_2EV]/`. `metrics=["houseload", "baseline", "optimized"]` writes only the aggregates REGAL reads (each about 170 MB for 1,000 houses). With a final house selection, the columns follow its order, and `<area>_ev_mapping.csv` gives the household and EV(s) of each column.
2. `find_peaks()`: cross-seed summary of monthly peak (import) and dip (export) power per area and household, in `Output/Articles/Aggregates/Summary/`.
3. `compare_tariffs_monthly()`: monthly peak and dip comparison across the four tariff options (0–3).
4. `average_areas(seed, tariff)`: averages a seed's per-area aggregates (SE1–SE4) into one Sweden-wide series, in `Summary_temp/`.

Known issues:

* With `n_ev=2`, the EV aggregates (`logged`, `driving`, `charge`, `public_charge`) are zeros, because the 2-EV columns have the suffixes `_1` and `_2`. `houseload`, `baseline` and `optimized` are correct.
* `build_netload_profiles(seed)` adds `optimized` to result CSVs of an older model version. The current outputs already have it; the function rewrites every result CSV, so do not run it on them.
* `find_peaks()` needs the `sell_el` aggregate and all four areas of each tariff; `compare_tariffs_monthly()` needs all four tariff options, the collective one included.
* `load_profiles()` and `build_profiles()` belong to an earlier PV and home battery model ([MANORS_loop.jl](../MANORS_loop.jl)) and are kept only for reference.
