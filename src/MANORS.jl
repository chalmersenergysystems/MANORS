module MANORS

export makeparameters, makevariables, makeconstraints, makemodel, runmodel

using DataFrames, JuMP, Dates, Random
import CSV, XLSX, HiGHS, Gurobi, TOML

const AxisArray = Containers.DenseAxisArray

# Core: inputs, model, run
include("main_inputdata.jl")
include("main_model.jl")

nothing

end # module