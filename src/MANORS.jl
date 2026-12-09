module MANORS

export makeparameters, makevariables, makeconstraints, makemodel
export make_house_selection, runmodel

using DataFrames, JuMP, Dates, Random
import CSV, HiGHS, Gurobi, TOML

const AxisArray = Containers.DenseAxisArray

# Core: inputs, model, house selection, run
include("main_inputdata.jl")
include("main_model.jl")
include("house_selection.jl")
include("main_run.jl")

# Extensions: input data + model terms
include("ev_inputdata.jl")
include("ev_extension.jl")

nothing

end # module