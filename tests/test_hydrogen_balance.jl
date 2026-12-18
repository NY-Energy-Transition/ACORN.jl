# Tests of the hydrogen query (src/queries/hydrogen_balance.jl) on a small zonal.nc, against values computed by hand.
# From the repository root:
#
#     julia --project=. tests/test_hydrogen_balance.jl
#
# With year folders (each holding zonal.nc) as arguments, the test also runs the query on them and checks that every
# row balances and that New York's curtailment, electrolysis, production and use are the sums of its zones'.
#
#     julia --project=. tests/test_hydrogen_balance.jl <year folder> [<year folder> ...]
using Test
import Dates
import NCDatasets
import ACORN
using ACORN: hydrogen_balance

const ZONES = ["A", "K", "PJM"]
const TYPES = ["gas_cc", "hydrogen", "wind_onshore", "solar_upv"]
# Four hours across the end of January
const TIMES = [Dates.DateTime(2019, 1, 31, 22), Dates.DateTime(2019, 1, 31, 23), Dates.DateTime(2019, 2, 1, 0),
               Dates.DateTime(2019, 2, 1, 1)]

# zonal.nc with curtailment (MW) and hydrogen use (MMBtu) by zone; PJM is outside New York and must not count
function write_zonal(dir; fuels=["Natural Gas", "hydrogen"])
    T, N = length(TIMES), length(ZONES)
    curtailed = fill(NaN, T, N, length(TYPES))       # NaN for the types that are not curtailable, as ACORN writes it
    curtailed[:, :, 3] .= [10 0 100; 0 0 100; 20 0 100; 0 5 100]   # wind_onshore: hours × zones
    curtailed[:, :, 4] .= [0 0 100; 5 0 100; 0 0 100; 0 0 100]     # solar_upv
    fuel = zeros(T, N, 2)
    fuel[:, :, 1] .= 500                                           # natural gas, not counted
    fuel[:, :, 2] .= [0 50 999; 30 0 999; 0 0 999; 0 10 999]       # hydrogen (or rng)
    NCDatasets.NCDataset(joinpath(dir, "zonal.nc"), "c") do ds
        put(name, a, dims) = NCDatasets.defVar(ds, name, Float32.(ndims(a) > 1 ? permutedims(a, ndims(a):-1:1) : a),
                                               reverse(dims))
        NCDatasets.defVar(ds, "time", TIMES, ("time",))
        NCDatasets.defVar(ds, "zone", ZONES, ("zone",))
        NCDatasets.defVar(ds, "zone_in_new_york", Int8[1, 1, 0], ("zone",))
        NCDatasets.defVar(ds, "type", TYPES, ("type",))
        NCDatasets.defVar(ds, "fuel", fuels, ("fuel",))
        put("curtailed_mw", curtailed, ("time", "zone", "type"))
        put("fuel_mmbtu", fuel, ("time", "zone", "fuel"))
    end
    return dir
end

row(out, pool, period) = only(filter(r -> r.pool == pool && r.period == period, out))
vals(r) = (r.curtailed_mwh, r.electrolysis_mwh, r.electrolysis_peak_mw, r.production_mmbtu, r.use_mmbtu,
           r.shortfall_no_storage_mmbtu, r.surplus_no_storage_mmbtu, r.shortfall_with_storage_mmbtu,
           r.surplus_with_storage_mmbtu)

function balances(out)
    for r in eachrow(out)
        net = r.production_mmbtu - r.use_mmbtu
        @test net ≈ r.surplus_no_storage_mmbtu - r.shortfall_no_storage_mmbtu atol = 1e-6
        @test net ≈ r.surplus_with_storage_mmbtu - r.shortfall_with_storage_mmbtu atol = 1e-6
        @test r.shortfall_with_storage_mmbtu <= r.shortfall_no_storage_mmbtu + 1e-6
    end
end

# 50 kWh/kg and 0.1 MMBtu/kg make 2 MMBtu of hydrogen per MWh
const KW = (; kwh_per_kg=50, mmbtu_per_kg=0.1)

@testset "hydrogen_balance by hand" begin
    dir = write_zonal(mktempdir())
    out = hydrogen_balance(dir; KW...)
    @test unique(out.pool) == ["A", "K", "NY"]
    @test unique(out.period) == vcat(Dates.monthabbr.(1:12), "year")
    @test size(out, 1) == 3 * 13
    # A: curtailment [10, 5, 20, 0] MW, production [20, 10, 40, 0] MMBtu, use [0, 30, 0, 0] MMBtu
    @test all(vals(row(out, "A", "Jan")) .≈ (15, 15, 10, 30, 30, 20, 20, 0, 0))
    @test all(vals(row(out, "A", "Feb")) .≈ (20, 20, 20, 40, 0, 0, 40, 0, 40))
    @test all(vals(row(out, "A", "year")) .≈ (35, 35, 20, 70, 30, 20, 60, 0, 40))
    # K: production [0, 0, 0, 10] MMBtu, use [50, 0, 0, 10] MMBtu
    @test all(vals(row(out, "K", "Jan")) .≈ (0, 0, 0, 0, 50, 50, 0, 50, 0))
    @test all(vals(row(out, "K", "Feb")) .≈ (5, 5, 5, 10, 10, 0, 0, 0, 0))
    # New York: production [20, 10, 40, 10] MMBtu, use [50, 30, 0, 10] MMBtu
    @test all(vals(row(out, "NY", "Jan")) .≈ (15, 15, 10, 30, 80, 50, 0, 50, 0))
    @test all(vals(row(out, "NY", "Feb")) .≈ (25, 25, 20, 50, 10, 0, 40, 0, 40))
    @test all(vals(row(out, "NY", "year")) .≈ (40, 40, 20, 80, 90, 50, 40, 10, 0))
    @test all(vals(row(out, "NY", "Mar")) .== 0)
    balances(out)
end

@testset "electrolyzer capacity, types and heating value" begin
    dir = write_zonal(mktempdir())
    # A's electrolysis is capped at 12 MW; K has no electrolyzer
    out = hydrogen_balance(dir; KW..., electrolyzer_mw=Dict("A" => 12))
    @test row(out, "A", "year").electrolysis_mwh ≈ 10 + 5 + 12
    @test row(out, "A", "year").curtailed_mwh ≈ 35
    @test row(out, "K", "year").production_mmbtu == 0
    @test row(out, "NY", "year").production_mmbtu ≈ 2 * 27
    balances(out)
    # Solar alone
    @test row(hydrogen_balance(dir; KW..., types=["solar_upv"]), "A", "year").curtailed_mwh ≈ 5
    # The defaults: 55 kWh/kg at hydrogen's higher heating value, 61,013 Btu/lb
    @test ACORN.HYDROGEN_HHV_MMBTU_PER_KG ≈ 0.13451 atol = 1e-5
    @test row(hydrogen_balance(dir), "NY", "year").production_mmbtu ≈ 40 * 1000 / 55 * ACORN.HYDROGEN_HHV_MMBTU_PER_KG
    @test_throws ErrorException hydrogen_balance(dir; types=["gas_cc"])
    @test_throws ErrorException hydrogen_balance(dir; electrolyzer_mw=Dict("PJM" => 10))
    @test_throws ErrorException hydrogen_balance(dir; electrolyzer_mw=Dict("A" => -1))
    @test_throws ErrorException hydrogen_balance(dir; kwh_per_kg=0)
end

@testset "hydrogen units burning renewable natural gas" begin
    out = hydrogen_balance(write_zonal(mktempdir(); fuels=["Natural Gas", "rng"]); KW...)
    @test all(out.use_mmbtu .== 0)
    @test row(out, "NY", "year").surplus_with_storage_mmbtu ≈ 80
end

for dir in ARGS
    @testset "hydrogen_balance on $dir" begin
        out = hydrogen_balance(dir)
        balances(out)
        zones = setdiff(unique(out.pool), ["NY"])
        for period in unique(out.period), col in (:curtailed_mwh, :electrolysis_mwh, :production_mmbtu, :use_mmbtu)
            @test row(out, "NY", period)[col] ≈ sum(row(out, z, period)[col] for z in zones) rtol = 1e-9
        end
        ny = row(out, "NY", "year")
        println(dir, ": curtailed ", round(ny.curtailed_mwh), " MWh, production ", round(ny.production_mmbtu),
                " MMBtu, use ", round(ny.use_mmbtu), " MMBtu")
    end
end
