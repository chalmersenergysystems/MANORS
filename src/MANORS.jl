module MANORS

export makeparameters_shared, makeparameters, makevariables, makeconstraints, makemodel, makemodel_collective
export make_house_selection, runmodel
export collect_results, find_peaks, compare_tariffs, average_over_areas 

using DataFrames, JuMP, Dates, Random
import CSV, HiGHS, Gurobi, TOML

const AxisArray = Containers.DenseAxisArray

# Core: inputs, model, house selection, run
include("main_inputdata.jl")
include("main_model.jl")
include("house_selection.jl")
include("main_run.jl")

# Postprocess: results, peaks, tariff comparison, averages
include("postprocess.jl")

# PV extension: input data + model terms
include("ev_inputdata.jl")
include("ev_extension.jl")

nothing

end # module