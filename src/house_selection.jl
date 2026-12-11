# Shared house selection, 2 EVs per house: same houses, order and first EV in every run (REGAL needs matching sets)
# Selection file names for the seed of the config ([run] random_seed)
selection_file(cfg) = joinpath(selection_dir(cfg), "house_selection_seed$(cfg.run.random_seed).csv")
final_selection_file(cfg) = joinpath(selection_dir(cfg), "house_selection_seed$(cfg.run.random_seed)_final.csv")

# Read a selection file (candidate or final) into a DataFrame
read_selection(file) = CSV.read(file, DataFrame; types = Dict(:profile => String))              # profile ids stay strings

# Write <selection_dir>/house_selection_seed<seed>.csv: candidates in pool order (pool = nothing: seeded random order), each with 2 different EVs
# Seed ([run] random_seed) and inputs (input_dir) from the config files, as for runmodel
# EVs from seeded shuffles; each further pass over the EVs uses the next week shift 0, +1, -1, +2, -2, …
function make_house_selection(config_files...; n_houses, evshift_weeks = 2, pool = POOL_FILE)
    cfg  = load_configs(config_files...)
    seed = cfg.run.random_seed

    # Check if the selection file already exists
    isfile(selection_file(cfg)) && error("$(selection_file(cfg)) exists: delete it or choose another seed.")

    # Read the pool of candidate houses and their fuse sizes
    facility_df = CSV.read(joinpath(input_dir(cfg), "facility.csv"), DataFrame)
    fuse = Dict(String(r.facility_id) => r.contract_fuse_size for r in eachrow(facility_df))
    header = String.(propertynames(CSV.File(joinpath(input_dir(cfg), cfg.data.houses_file); limit=1)))  # house ids only
    houses = [p for p in header if p ∉ ("id_timestamp", "time") && !ismissing(get(fuse, p, missing))]
    rng = MersenneTwister(seed)
    if pool === nothing
        order = shuffle(rng, houses)
    else
        order = String.(read_selection(pool).profile)
        unknown = setdiff(order, houses)
        isempty(unknown) || error("$(length(unknown)) houses in $pool lack a load profile or a known fuse size, e.g. $(first(unknown)).")
        allunique(order) || error("$pool lists some houses more than once.")
    end
    length(order) >= n_houses || error("Only $(length(order)) candidate houses, cannot select $n_houses.")

    ev_ids = all_ev_ids(cfg)
    length(ev_ids) >= 2 || error("Need at least 2 EV profiles.")
    shifts = vcat(0, [s for w in 1:evshift_weeks for s in (w, -w)])      # 0, +1, -1, +2, -2, ...

    # Slots: one (EV, shift) per EV and pass, passes until 2 per candidate; house k takes slots 2k-1 and 2k
    slots = Tuple{String, Int}[]
    npass = 0
    while length(slots) < 2 * length(order)
        npass += 1
        shift = shifts[mod1(npass, length(shifts))]
        for ev in shuffle(rng, ev_ids)
            push!(slots, (ev, shift))
        end
    end
    needed = cld(2 * n_houses, length(ev_ids))         # passes used by the first n_houses candidates
    needed > length(shifts) && @warn "$needed passes over the EVs but only $(length(shifts)) week shifts: " *
                                     "some houses share an EV with the same shift (raise evshift_weeks)."

    ev1, sh1, ev2, sh2 = String[], Int[], String[], Int[]
    for k in eachindex(order)
        a, b = slots[2k-1], slots[2k]
        if a[1] == b[1]                                   # same car twice: swap with the next slot holding another car
            j = findnext(s -> s[1] != a[1], slots, 2k + 1)
            j === nothing && error("Cannot give house $k two different EVs.")
            slots[2k], slots[j] = slots[j], slots[2k]
            b = slots[2k]
        end
        push!(ev1, a[1]); push!(sh1, a[2]); push!(ev2, b[1]); push!(sh2, b[2])
    end
    df = DataFrame(order=1:length(order), profile=order, fuse=[fuse[p] for p in order],
                   ev_1=ev1, shift_1=sh1, ev_2=ev2, shift_2=sh2, n_houses=n_houses)
    CSV.write(selection_file(cfg), df)
    isfile(final_selection_file(cfg)) && @warn "An old final selection exists ($(final_selection_file(cfg))); delete it to start a new one."
    println("Saved $(selection_file(cfg)): $(nrow(df)) candidate houses ($(count(==(16), df.fuse)) with 16 A) " *
            (pool === nothing ? "in random order, " : "in the order of $(basename(pool)), ") *
            "$(length(ev_ids)) EVs, $(npass) pass(es) over the EVs. The first 2-EV run keeps the first $n_houses that solve.")
    return df
end

# Final selection (fixed by the first 2-EV run)
read_final_selection(cfg) = read_selection(final_selection_file(cfg))

# Candidate houses (before the final selection)
read_candidates(cfg) = read_selection(selection_file(cfg))

# EV ids and week shifts of a selection row for n_ev EVs (0, 1 or 2; 1 = first EV only)
ev_spec(row, n_ev) = Tuple{Symbol, Int}[(Symbol(row[Symbol("ev_$k")]), row[Symbol("shift_$k")]) for k in 1:n_ev]

# Name of an EV in output files: id, plus the week shift if it is not zero (e.g. abc123w-1)
ev_name(ev, shift) = shift == 0 ? String(ev) : "$(ev)w$(shift > 0 ? "+" : "")$(shift)"
