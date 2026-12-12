# --- Project paths ---
# Input/ and Output/ live at the repository root (both git-ignored). The house pool and the tariff tables have fixed
# paths; all other inputs are in data.input_dir, a subfolder of Input/ ("" = Input/ itself) holding the run's inputs.
const INPUT_PATH  = normpath(joinpath(@__DIR__, "..", "Input"))
const OUTPUT_PATH = normpath(joinpath(@__DIR__, "..", "Output"))

# Ordered pool of candidate houses (make_house_selection, default pipeline only)
const POOL_FILE = joinpath(INPUT_PATH, "house_pool", "house_pool_v2.csv")

# Per-kWh tariff tables (shared by all runs): €/MWh excl. VAT per area × dwelling × component, built by scripts/build_tariffs.jl
const TARIFF_DIR = joinpath(INPUT_PATH, "tariffs")
tariff_file(year::Int) = joinpath(TARIFF_DIR, "tariffs_$(year).csv")

# Input data paths derived from the config (data.input_dir)
input_dir(cfg)     = normpath(joinpath(INPUT_PATH, cfg.data.input_dir))                      # prices, house profiles (data.houses_file), facility.csv
selection_dir(cfg) = joinpath(input_dir(cfg), "house_selection")                             # candidate and final house selections
ev_dir(cfg)        = joinpath(input_dir(cfg), "ev_data")                                     # EV time series and battery capacities

# EV ids: the columns of chargeenergy.csv (all EVs in the EV files are used)
all_ev_ids(cfg) = [c for c in String.(propertynames(CSV.File(joinpath(ev_dir(cfg), "chargeenergy.csv"); limit=1))) if c ∉ ("id_timestamp", "time")]

# --- Core model constants ---
# Conversion factor from fuse size (A) to max power (kW), assuming tri-phase and 400V
const FUSE_TO_POWER_FACTOR = sqrt(3) * 0.4

# Overload tolerance of the main fuse, applied at the bound of Buy (0.10 = 10 %)
const OVERLOAD_TOL = 0.10

# Conversion factor from kWh to MWh for cost calculations
const kWh_to_MWh = 1 / 1000

# Month names and their corresponding number of 15-min timesteps in the synthetic non-leap year 2023
const MONTHS = [:January, :February, :March, :April, :May, :June, :July, :August, :September, :October, :November, :December]
const MONTH_TIMESTEPS = Dict(
    :January   => 1:2976,
    :February  => 2977:5664,
    :March     => 5665:8640,
    :April     => 8641:11520,
    :May       => 11521:14496,
    :June      => 14497:17376,
    :July      => 17377:20352,
    :August    => 20353:23328,
    :September => 23329:26208,
    :October   => 26209:29184,
    :November  => 29185:32064,
    :December  => 32065:35040
)

# Number of 15-min timesteps in day and in a week
const STEPS_PER_DAY = 24 * 4
const WEEK_STEPS = 7 * STEPS_PER_DAY

# Steps of the day (0-based within the day) that set the peak of the daytime power tariff: 07:00-19:45
const DAYTIME_STEPS = 28:79

# --- General data preparation functions ----
# Clean up dataframes
function df_cleanup!(df)
    # Define columns to keep
    if "id_timestamp" in names(df)
        cols_to_keep = names(select(df, Not(:id_timestamp)))
    else
        cols_to_keep = names(df)
    end
    # Replace missing values with zeros
    for col in cols_to_keep
        df[!, col] = coalesce.(df[!, col], 0.0)
    end
    # Create time column and remove "id_timestamp" column
    df.time = 1:nrow(df)
    select!(df, :time, cols_to_keep...)
end

# Convert cleaned dataframes to AxisArrays for easier indexing in the model
function df_to_axisarray(df)
    row_names = df[!, 1]
    # Remove the time column
    if "time" in names(df)
        select!(df, Not(:time))
    end

    col_names = Symbol.(names(df))

    return AxisArray(Matrix(df), row_names, col_names)
end

# --- Specific data preparation functions ---
# Hourly NordPool prices (SE1–SE4) for priceyear mapped to the 15-min synthetic 2023 calendar (35,040 steps, same weekday/closest date, DST spring/autumn hour fixes).
function elprice_synthetic_year(df, priceyear)
    areas = (:SE1, :SE2, :SE3, :SE4)
    start = DateTime.(string.(df."Delivery Start (CET)"), dateformat"dd.mm.yyyy HH:MM:SS")
    days = Date(priceyear, 1, 1):Day(1):Date(priceyear, 12, 31)
    hourly = Dict(a => fill(NaN, length(days), 24) for a in areas)
    for (i, t) in enumerate(start)
        year(t) == priceyear || continue
        d, h = Dates.value(Date(t) - first(days)) + 1, hour(t) + 1
        isnan(hourly[:SE1][d, h]) || continue                     # repeated autumn hour: first kept
        for a in areas
            hourly[a][d, h] = df[i, a]
        end
    end
    for a in areas, d in 1:length(days), h in 2:24            # missing spring hour: the hour before
        isnan(hourly[a][d, h]) && (hourly[a][d, h] = hourly[a][d, h-1])
    end
    any(isnan, hourly[:SE1]) && error("Prices of $priceyear incomplete.")
    src = map(Date(2023, 1, 1):Day(1):Date(2023, 12, 31)) do s
        c = Date(priceyear, month(s), day(s))
        d = c + Day(mod(dayofweek(s) - dayofweek(c) + 3, 7) - 3)    # same weekday, at most 3 days away
        d < first(days) && (d += Day(7))
        d > last(days) && (d -= Day(7))
        Dates.value(d - first(days)) + 1
    end
    return NamedTuple{areas}(Tuple(repeat(vec(permutedims(hourly[a][src, :])), inner=4) for a in areas))
end

# --- Main functions ---
# Read input data from input_dir(cfg): electricity prices (NordPool, synthetic 2023 calendar or raw rows), load profiles
function read_input_data(cfg)
    (; price_year, houses_file, price_calendar) = cfg.data
    dir = input_dir(cfg)
    # Read electricity price data from NordPool
    println("Running with electricity price data from NordPool for $price_year ($price_calendar calendar)")
    elprice_df = CSV.read(joinpath(dir, "supersecret_elprice$price_year.csv"), DataFrame, delim=";")
    rename!(elprice_df, Symbol("SE1 Price (EUR)") => :SE1,
                        Symbol("SE2 Price (EUR)") => :SE2,
                        Symbol("SE3 Price (EUR)") => :SE3,
                        Symbol("SE4 Price (EUR)") => :SE4)
    areas = (:SE1, :SE2, :SE3, :SE4)
    price = price_calendar == "raw" ?
        NamedTuple{areas}(Tuple(repeat(Float64.(elprice_df[!, a]), inner=4) for a in areas)) :   # €/MWh, hourly rows ×4 (as in tag evtariff-ssrn)
        elprice_synthetic_year(elprice_df, price_year)                                          # €/MWh, "synth"

    # Read consumption profiles from CSV files
    loadHH_df = CSV.read(joinpath(dir, houses_file), DataFrame)
    # Clean up dataframes
    loadHH_df = df_cleanup!(loadHH_df)
    # Convert to AxisArrays
    loadHH = df_to_axisarray(loadHH_df)

    # Collect data for return
    profiles = (; loadHH)

    return (; price, profiles)
end

# Tariff table of [tariff] tariff_year as Dict((area, dwelling, component) => €/MWh excl. VAT), e.g. (:SE3, :house, :transfer)
function read_tariffs(cfg)
    file = tariff_file(cfg.tariff.tariff_year)
    isfile(file) || error("No tariff table $file: run scripts/build_tariffs.jl for $(cfg.tariff.tariff_year) first.")
    df = CSV.read(file, DataFrame)
    return Dict((Symbol(r.elomrade), Symbol(r.dwelling), Symbol(r.component)) => Float64(r.value_eur_mwh_excl_vat) for r in eachrow(df))
end