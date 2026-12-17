# Tests of the neighbors' monthly load factors and adders (src/neighbors.jl): monthly_factors.csv's factor and its
# optional add_mw column. From the repository root:
#
#     julia --project=. tests/test_neighbor_load.jl
using Test
using CSV, DataFrames, Dates
using InfrastructureSystems, PowerSystems, PowerSimulations
include(joinpath(@__DIR__, "..", "src", "neighbors.jl"))

const REGIONS = ["IESO", "ISONE"]

# A config/neighbors folder holding only monthly_factors.csv, with these columns
function factors_dir(columns)
    dir = mktempdir()
    CSV.write(joinpath(dir, "monthly_factors.csv"), DataFrame(columns))
    return dir
end
by_region(add) = (region=repeat(REGIONS; inner=12), month=repeat(1:12, 2), factor=fill(1.0, 24), add_mw=add)

@testset "no add_mw column: nothing is added" begin
    dir = factors_dir((month=1:12, factor=fill(1.5, 12)))
    @test neighbor_adders(dir, REGIONS) == Dict(r => Dict(m => 0.0 for m in 1:12) for r in REGIONS)
    @test neighbor_factors(dir, REGIONS)["IESO"][7] == 1.5
end

@testset "add_mw by region and month" begin
    add = vcat(1000.0 .* (1:12), zeros(12))
    a = neighbor_adders(factors_dir(by_region(add)), REGIONS)
    @test a["IESO"][1] == 1000.0 && a["IESO"][12] == 12000.0
    @test all(==(0.0), values(a["ISONE"]))
end

@testset "add_mw without a region column applies to every region" begin
    a = neighbor_adders(factors_dir((month=1:12, factor=fill(1.0, 12), add_mw=fill(250.0, 12))), REGIONS)
    @test a["IESO"] == a["ISONE"] == Dict(m => 250.0 for m in 1:12)
end

@testset "add_mw must be a number in every month" begin
    add = Union{Float64,Missing}[fill(1.0, 23); missing]
    @test_throws ErrorException neighbor_adders(factors_dir(by_region(add)), REGIONS)
    @test_throws ErrorException neighbor_adders(factors_dir(by_region([fill(1.0, 23); Inf])), REGIONS)
end
