# Tests of New York's emissions attribution (src/regional_co2.jl, src/regional_co2_results.jl): cases computed by
# hand, storage's stock, the conservation of each component, the adapter on a small zonal.nc, and the accounting
# conventions. From the repository root:
#
#     julia --project=. tests/test_regional_co2.jl
#
# With year folders (each holding zonal.nc) as arguments, the test also attributes their emissions and checks
# conservation for each component:
#
#     julia --project=. tests/test_regional_co2.jl <year folder> [<year folder> ...]
using Test
import Dates
import NCDatasets
using Random: Xoshiro
import ACORN
using ACORN: regional_co2, StorageStock

col(v...) = Float64[v...]
mat(rows...) = permutedims(hcat([Float64.(r) for r in rows]...))   # one row per hour
none(T) = (; partners=String[], import_mw=zeros(T, 0), export_mw=zeros(T, 0), partner_intensity=zeros(T, 0))

@testset "one partner" begin
    # 100 MW of New York's units at 0.5 t/MWh and 50 MW from A at 0.8 t/MWh serve 150 MW
    res = regional_co2(col(100), col(50), col(150); partners=["A"], import_mw=mat([50]), export_mw=mat([0]),
                       partner_intensity=mat([0.8]), region="NY")
    @test res.origins == ["NY", "A"]
    @test res.intensity[1, :] ≈ [50 / 150, 40 / 150]
    @test res.consumption_co2_t[1, :] ≈ [50, 40]
    @test res.imported_co2_t[1, 1] ≈ 40
    @test res.balance_residual_mw == [0.0]
end

@testset "two partners and an export hour" begin
    # Hour 1: 100 MW at 0.5 t/MWh, 30 MW from A at 1 t/MWh and 20 MW from B at 0 serve 150 MW.
    # Hour 2: 140 MW at 0.5 t/MWh serve 100 MW and send 40 MW to A.
    res = regional_co2(col(100, 140), col(50, 70), col(150, 100); partners=["A", "B"],
                       import_mw=mat([30, 20], [0, 0]), export_mw=mat([0, 0], [40, 0]),
                       partner_intensity=mat([1.0, 0.0], [1.0, 0.0]), region="NY")
    @test res.intensity[1, :] ≈ [50 / 150, 30 / 150, 0]
    @test res.intensity[2, :] ≈ [0.5, 0, 0]
    @test res.consumption_co2_t[1, :] ≈ [50, 30, 0]
    @test res.consumption_co2_t[2, :] ≈ [50, 0, 0]
    @test res.export_co2_t[2, 1, :] ≈ [20, 0, 0]
    @test sum(res.export_co2_t[:, 2, :]) == 0
    @test maximum(abs, res.balance_residual_mw) < 1e-12
end

@testset "storage round trip" begin
    # Hour 1: 100 MW at 0.5 t/MWh serve 50 MW and charge 50 MW at 0.9: 45 MWh stored, holding 25 t (25/45 t per MWh
    # stored). Hour 2: discharging 20 MW at 0.9 draws 20/0.9 of the 45 MWh and takes 25 (20/0.9)/45 t from the stock;
    # 80 MW of units with no CO2 serve the rest of the 100 MW. Hour 3: the rest of the stock serves part of 100 MW.
    left = 45 - 20 / 0.9
    sto = StorageStock(col(50, 0, 0), col(0, 20, left * 0.9), col(45, left, 0), 0.9, 0.9)
    gen = col(100, 80, 100 - left * 0.9)
    res = regional_co2(gen, col(50, 0, 0), col(50, 100, 100); none(3)..., region="NY", storage=[sto])
    taken = 25 * (20 / 0.9) / 45
    @test res.origins == ["NY", ACORN.INITIAL_STOCK_ORIGIN]
    @test res.storage_initial_co2_t == zeros(1, 2)
    @test res.storage_charge_co2_t[:, 1, 1] ≈ [25, 0, 0]
    @test res.storage_discharge_co2_t[:, 1, 1] ≈ [0, taken, 25 - taken]
    @test res.storage_co2_t[:, 1, 1] ≈ [25, 25 - taken, 0] atol = 1e-12
    @test res.intensity[:, 1] ≈ [0.5, taken / 100, (25 - taken) / 100]
    # Each MWh delivered carries the stock's intensity over the discharging efficiency
    @test res.storage_discharge_co2_t[2, 1, 1] / 20 ≈ (25 / 45) / 0.9
    @test sum(res.consumption_co2_t) ≈ 50
    @test maximum(abs, res.balance_residual_mw) < 1e-12
end

@testset "unequal efficiencies" begin
    # Hour 1: 100 MW at 0.5 t/MWh serve 50 MW and charge 50 MW at 0.8: 40 MWh stored, holding 25 t. Hour 2: 19 MW
    # discharged at 0.95 draws 20 of the 40 MWh, so half the stock, 12.5 t
    sto = StorageStock(col(50, 0), col(0, 19), col(40, 20), 0.8, 0.95)
    res = regional_co2(col(100, 81), col(50, 0), col(50, 100); none(2)..., region="NY", storage=[sto])
    @test res.storage_initial_co2_t == zeros(1, 2)
    @test res.storage_discharge_co2_t[:, 1, 1] ≈ [0, 12.5]
    @test res.storage_co2_t[:, 1, 1] ≈ [25, 12.5]
    @test res.consumption_co2_t[2, 1] ≈ 12.5
end

@testset "charging and discharging in the same hour" begin
    # Hour 1 stores 45 MWh holding 25 t as above. Hour 2: the stock discharges 19 MW (drawing 19/0.9 MWh) and charges
    # 10 MW; 81 MW of units with no CO2 serve 90 MW. The discharge comes first and sets the hour's intensity, which the
    # charging then carries back into the stock.
    sto = StorageStock(col(50, 10), col(0, 19), col(45, 45 + 9 - 19 / 0.9), 0.9, 0.9)
    res = regional_co2(col(100, 81), col(50, 0), col(50, 90); none(2)..., region="NY", storage=[sto])
    out = 25 * (19 / 0.9) / 45
    x = out / (81 + 19)
    @test res.storage_discharge_co2_t[2, 1, 1] ≈ out
    @test sum(res.intensity[2, :]) ≈ x
    @test res.storage_charge_co2_t[2, 1, 1] ≈ 10 * x
    @test res.storage_co2_t[2, 1, 1] ≈ 25 - out + 10 * x
    @test sum(res.consumption_co2_t[2, :]) ≈ 90 * x
    @test maximum(abs, res.balance_residual_mw) < 1e-12
end

@testset "storage at the start" begin
    # 10 MWh stored at the start, all discharged in hour 1 (9 MW at 0.9), beside 100 MW of units at 0.5 t/MWh and
    # 50 MW from A at 0.2 t/MWh, serving 159 MW. The stock at the start takes the hour's intensity of units and
    # imports, (50 + 10) / 150 = 0.4 t/MWh: 4 t.
    sto = StorageStock(col(0), col(9), col(0), 0.9, 0.9)
    res = regional_co2(col(100), col(50), col(159); partners=["A"], import_mw=mat([50]), export_mw=mat([0]),
                       partner_intensity=mat([0.2]), region="NY", storage=[sto])
    @test res.storage_initial_co2_t[1, :] ≈ [0, 0, 4]
    @test res.intensity[1, :] ≈ [50, 10, 4] ./ 159
    @test res.consumption_co2_t[1, :] ≈ [50, 10, 4]
end

@testset "excess and an hour without supply" begin
    # 100 MW at 0.5 t/MWh serve 90 MW and 10 MW leave as excess, carrying 5 t
    res = regional_co2(col(100), col(50), col(90); none(1)..., region="NY", excess_mw=col(10))
    @test res.excess_co2_t[1, :] ≈ [5]
    @test res.consumption_co2_t[1, :] ≈ [45]
    @test res.balance_residual_mw == [0.0]
    # 3 t emitted in an hour with no supply has no intensity to carry it
    res = regional_co2(col(0), col(3), col(0); none(1)..., region="NY")
    @test res.unattributed_co2_t == [3.0]
    @test res.intensity == zeros(1, 1)
end

@testset "conservation with partners, exports and storage" begin
    # 48 hours of made-up flows, balanced: the served load is what is left of the supply
    rng = Xoshiro(1)
    T = 48
    gen = 300 .* rand(rng, T) .+ 100
    co2 = gen .* 0.6 .* rand(rng, T)
    imp = [rand(rng) < 0.6 ? 80 * rand(rng) : 0.0 for _ in 1:T, _ in 1:3]
    exp = [imp[t, k] == 0 ? 40 * rand(rng) : 0.0 for t in 1:T, k in 1:3]
    ρ = rand(rng, T, 3)
    ch = [rand(rng) < 0.5 ? 30 * rand(rng) : 0.0 for _ in 1:T]
    dis = [rand(rng) < 0.5 ? 25 * rand(rng) : 0.0 for _ in 1:T]   # some hours both charge and discharge
    energy = cumsum(0.92 .* ch .- dis ./ 0.95) .+ 300
    sto = StorageStock(ch, dis, energy, 0.92, 0.95)
    served = gen .+ dis .+ vec(sum(imp; dims=2)) .- vec(sum(exp; dims=2)) .- ch
    @assert all(>(0), served)
    res = regional_co2(gen, co2, served; partners=["A", "B", "C"], import_mw=imp, export_mw=exp, partner_intensity=ρ,
                       region="NY", storage=[sto])
    Δstock = sum(res.storage_co2_t[end, :, :]) - sum(res.storage_initial_co2_t)
    @test sum(co2) + sum(res.imported_co2_t) ≈ sum(res.consumption_co2_t) + sum(res.export_co2_t) + Δstock
    # Each origin on its own: A's imported CO2 ends in consumption, exports or the stock
    @test sum(res.imported_co2_t[:, 1]) ≈ sum(res.consumption_co2_t[:, 2]) + sum(res.export_co2_t[:, :, 2]) +
                                          sum(res.storage_co2_t[end, :, 2])
    @test maximum(abs, res.balance_residual_mw) < 1e-9
end

@testset "input checks" begin
    @test_throws DimensionMismatch regional_co2(col(1, 1), col(1), col(1); none(1)...)
    @test_throws ArgumentError regional_co2(col(1), col(1), col(1); partners=["A"], import_mw=mat([-1]),
                                            export_mw=mat([0]), partner_intensity=mat([0]))
    @test_throws ArgumentError regional_co2(col(1), col(1), col(1); partners=["NY"], import_mw=mat([0]),
                                            export_mw=mat([0]), partner_intensity=mat([0]), region="NY")
    @test_throws ArgumentError regional_co2(col(1), col(1), col(1); none(1)...,
                                            storage=[StorageStock(col(0), col(0), col(0), 1.5, 0.9)])
    @test_throws ArgumentError regional_co2(col(1), col(NaN), col(1); none(1)...)
    # Charging or discharging below -1e-6 MW is an error; a solver's smaller negatives are not
    @test_throws ArgumentError regional_co2(col(1), col(1), col(1); none(1)...,
                                            storage=[StorageStock(col(-1e-3), col(0), col(0), 0.9, 0.9)])
    tiny = StorageStock(col(-1e-7), col(0), col(0), 0.9, 0.9)
    @test regional_co2(col(1), col(1), col(1); none(1)..., storage=[tiny]).balance_residual_mw[1] ≈ 0 atol = 1e-6
end

# A two-hour zonal.nc with New York's zones A and K (K the reference zone), a transit area X and two neighbors, IESO
# and PJM. A->IESO has New York as zone_pair_from; IESO->K has the partner as zone_pair_from; PJM reaches New York
# only through X, and 50 MW loops A->X->K in both hours. Arrays are given time first and written as NCDatasets
# writes zonal.nc, with the dimensions reversed.
const ZONES = ["A", "K", "X", "IESO", "PJM"]
const PAIRS = [("A", "K"), ("A", "IESO"), ("IESO", "K"), ("A", "X"), ("X", "K"), ("X", "PJM"), ("IESO", "PJM")]

function write_zonal(dir; co2_ieso_h1=20.0, neighbors="nodes")
    T, N = 2, length(ZONES)
    zi(z) = findfirst(==(z), ZONES)
    byzone(pairs...) = (a = zeros(T, N); for (z, v) in pairs; a[:, zi(z)] .= v; end; a)
    gen = byzone("A" => [200, 115], "IESO" => [100, 60], "PJM" => [300, 320])
    co2 = byzone("A" => [100, 57.5], "IESO" => [co2_ieso_h1, 12], "PJM" => [150, 160])
    biogenic = byzone("A" => [2, 0], "PJM" => [0, 4])
    gas = byzone("A" => [1000, 500], "IESO" => [400, 240], "PJM" => [3000, 3200])
    hydrogen = byzone("A" => [100, 0])
    load = byzone("K" => [180, 100], "IESO" => [80, 100], "PJM" => [330, 300])
    flow = Float64[100 0 20 80 50 30 5; 50 40 0 30 50 -20 5]   # hours × PAIRS
    charge, energy = zeros(T, N, 2), zeros(T, N, 2)
    charge[:, zi("A"), 1] .= [0, 10]
    energy[:, zi("A"), 1] .= [100, 100 + 0.92 * 10]
    NCDatasets.NCDataset(joinpath(dir, "zonal.nc"), "c") do ds
        ds.attrib["reference_zones"] = "K"
        put(name, a, dims) = NCDatasets.defVar(ds, name, Float32.(ndims(a) > 1 ? permutedims(a, ndims(a):-1:1) : a),
                                               reverse(dims))
        NCDatasets.defVar(ds, "time", [Dates.DateTime(2012, 1, 1, h) for h in 0:(T - 1)], ("time",))
        NCDatasets.defVar(ds, "zone", ZONES, ("zone",))
        NCDatasets.defVar(ds, "zone_in_new_york", Int8[1, 1, 0, 0, 0], ("zone",))
        NCDatasets.defVar(ds, "storage_type", ["battery", "pumped_hydro"], ("storage_type",))
        NCDatasets.defVar(ds, "fuel", ["Natural Gas", "hydrogen"], ("fuel",))
        NCDatasets.defVar(ds, "zone_pair_from", first.(PAIRS), ("zone_pair",))
        NCDatasets.defVar(ds, "zone_pair_to", last.(PAIRS), ("zone_pair",))
        put("generation_mw", reshape(gen, T, N, 1), ("time", "zone", "type"))
        put("co2_t", co2, ("time", "zone"))
        put("co2_biogenic_t", biogenic, ("time", "zone"))
        put("fuel_mmbtu", cat(gas, hydrogen; dims=3), ("time", "zone", "fuel"))
        put("load_mw", load, ("time", "zone"))
        put("load_after_flex_mw", load, ("time", "zone"))
        put("unserved_mw", zeros(T, N), ("time", "zone"))
        put("flow_mw", flow, ("time", "zone_pair"))
        put("reference_bus_unserved_mw", [0.0, 5.0], ("time",))
        put("reference_bus_excess_mw", [10.0, 0.0], ("time",))
        put("storage_charge_mw", charge, ("time", "zone", "storage_type"))
        put("storage_discharge_mw", zeros(T, N, 2), ("time", "zone", "storage_type"))
        put("storage_energy_mwh", energy, ("time", "zone", "storage_type"))
        put("source_import_mw", byzone("K" => [0, 10]), ("time", "zone"))
        put("source_export_mw", zeros(T, N), ("time", "zone"))
    end
    neighbors === nothing ||
        write(joinpath(dir, "timing.json"), """{"options": {"neighbors": "$neighbors"}}""")
    return dir
end

@testset "adapter on a small zonal.nc" begin
    dir = write_zonal(mktempdir())
    up = Dict("Natural Gas" => (co2=5.0, ch4=0.2))
    res = ACORN.regional_co2_results(dir; upstream=up)
    @test res.transit == ["X"]
    @test res.regions_outside == ["IESO", "PJM"]
    @test res.partners == ["IESO", "PJM", "HQ"]
    # A->IESO: New York sends 40 MW in hour 2; IESO->K: IESO sends 20 MW in hour 1; X->PJM: 30 MW out, then 20 in
    @test res.import_mw ≈ [20 0 0; 0 20 10]
    @test res.export_mw ≈ [0 30 0; 40 0 0]
    # The reference bus's unserved slack (5 MW in hour 2) comes off the served load
    @test res.served_load_mw ≈ [180, 95]
    @test res.checks.balance_residual_mw < 1e-4
    @test res.components == ["fossil_co2", "biogenic_co2", "ch4", "n2o", "upstream_co2", "upstream_ch4"]

    # Fossil CO2. Hour 1: x = (100 + 20 × 0.2) / 220; hour 2: x = (57.5 + 20 × 0.5) / 145, with 10 MW charging
    r = res.by_component["fossil_co2"]
    @test r.origins == ["NY", "IESO", "PJM", "HQ", ACORN.INITIAL_STOCK_ORIGIN]
    @test r.partner_intensity[1, 1] ≈ 0.2
    @test r.partner_intensity[2, 2] ≈ 0.5
    @test r.intensity[1, :] ≈ [100, 4, 0, 0, 0] ./ 220
    @test r.intensity[2, :] ≈ [57.5, 0, 10, 0, 0] ./ 145
    @test r.consumption_co2_t[1, :] ≈ 180 .* [100, 4, 0, 0, 0] ./ 220
    @test r.consumption_co2_t[2, :] ≈ 95 .* [57.5, 0, 10, 0, 0] ./ 145
    @test sum(r.export_co2_t[1, 2, :]) ≈ 30 * 104 / 220
    @test sum(r.export_co2_t[2, 1, :]) ≈ 40 * 67.5 / 145
    @test sum(r.excess_co2_t) ≈ 10 * 104 / 220
    # The 100 MWh stored at the start, at hour 1's intensity of units and imports
    @test r.storage_initial_co2_t[1, :] ≈ [0, 0, 0, 0, 100 * 104 / 220]
    @test sum(r.storage_co2_t[2, 1, :]) ≈ 100 * 104 / 220 + 10 * 67.5 / 145

    # Biogenic CO2, stack CH4 and upstream emissions follow the same flows
    @test res.by_component["biogenic_co2"].partner_intensity[2, 2] ≈ 4 / 320
    @test sum(res.by_component["ch4"].ny_production_t) ≈ 1500 * 1.0e-3 / 1000
    @test res.by_component["ch4"].partner_intensity[1, 1] ≈ 400 * 1.0e-3 / 1000 / 100
    @test sum(res.by_component["upstream_co2"].ny_production_t) ≈ 1500 * 5 / 1000
    @test sum(res.by_component["upstream_ch4"].ny_production_t) ≈ 1500 * 0.2 / 1000

    s = ACORN.co2_summary(res)[1, :]
    for c in ACORN.COMPONENTS
        @test abs(s["conservation_residual_$(c)_t"]) < 1e-9
    end
    @test s.export_HQ_mwh == 0
    @test s.sources_emissions == "0 (HQ)"
    hourly = ACORN.co2_hourly(res)
    @test "ny_intensity_fossil_co2_t_per_mwh" in names(hourly)
    @test "ny_storage_ch4_battery_t" in names(hourly)

    # The conventions: weighted sums of the components
    acc = ACORN.co2_accounting(res)
    @test acc.convention == ["study", "clcpa_2026", "clcpa_2019", "clcpa_2019_net", "co2_stack", "source_based"]
    cons(c) = sum(res.by_component[c].consumption_co2_t)
    @test acc[1, :co2e_t] ≈ cons("fossil_co2") + cons("biogenic_co2") + 28 * cons("ch4") + 265 * cons("n2o")
    @test acc[2, :co2e_t] ≈ cons("fossil_co2") + 28 * cons("ch4") + 265 * cons("n2o")
    gross_2019 = cons("fossil_co2") + cons("biogenic_co2") + 84 * cons("ch4") + 264 * cons("n2o") +
                 cons("upstream_co2") + 84 * cons("upstream_ch4")
    @test acc[3, :co2e_t] ≈ gross_2019
    @test acc[4, :co2e_t] ≈ gross_2019 - cons("biogenic_co2")
    @test cons("biogenic_co2") > 0
    @test acc[5, :co2e_t] ≈ cons("fossil_co2")
    @test acc[6, :co2e_t] ≈ 157.5
    @test acc[6, :external_co2e_t] == 0
    @test acc[5, :external_co2e_t] ≈ 180 * 4 / 220 + 95 * 10 / 145
    @test acc[1, :ny_consumption_co2e_from_IESO_t] ≈
          sum(w * sum(res.by_component[c].consumption_co2_t[:, 2])
              for (c, w) in ACORN.component_weights(ACORN.DEFAULT_CONVENTIONS[1]))
    # The upstream factors used, so that upstream = true without factors shows
    @test all(==("Natural Gas=5.0,0.2"), acc.upstream_factors)
    @test all(==("none"), ACORN.co2_accounting(ACORN.regional_co2_results(dir)).upstream_factors)
    # A convention passed by keyword: CO2 only, biogenic included
    mine = [ACORN.Convention("mine", "consumption", 20, true, false, false)]
    @test ACORN.co2_accounting(res; conventions=mine)[1, :co2e_t] ≈ cons("fossil_co2") + cons("biogenic_co2")
end

@testset "upstream factors" begin
    dir = mktempdir()
    file(text) = (p = joinpath(dir, "upstream_$(hash(text)).csv"); write(p, text); p)
    header = "fuel,co2_kg_per_mmbtu,ch4_kg_per_mmbtu\n"
    # Fuel names are stripped of spaces
    @test ACORN.read_upstream(file(header * " Natural Gas ,5,0.2\nCoal,3,1\n")) ==
          Dict("Natural Gas" => (co2=5.0, ch4=0.2), "Coal" => (co2=3.0, ch4=1.0))
    # A fuel twice, a blank factor, a factor that is not a number, a negative or infinite factor, and a fuel that
    # ACORN doesn't name are errors
    @test_throws ErrorException ACORN.read_upstream(file(header * "Coal,3,1\nCoal ,4,1\n"))
    @test_throws ErrorException ACORN.read_upstream(file(header * "Coal,,1\n"))
    @test_throws ErrorException ACORN.read_upstream(file(header * "Coal,three,1\n"))
    @test_throws ErrorException ACORN.read_upstream(file(header * "Coal,3,-1\n"))
    @test_throws ErrorException ACORN.read_upstream(file(header * "Coal,Inf,1\n"))
    @test_throws ErrorException ACORN.read_upstream(file(header * "NG,3,1\n"))
    @test_throws ErrorException ACORN.read_upstream(file("fuel,co2_kg_per_mmbtu\nCoal,3\n"))
    # The same checks on factors given directly; a known fuel that the run doesn't burn only warns
    zdir = write_zonal(mktempdir())
    @test_throws ErrorException ACORN.regional_co2_results(zdir; upstream=Dict("wood" => (co2=1.0, ch4=0.0)))
    @test_throws ErrorException ACORN.regional_co2_results(zdir; upstream=Dict("Coal" => (co2=NaN, ch4=0.0)))
    coal = Dict("Coal" => (co2=1.0, ch4=0.0))
    res = @test_logs (:warn, r"burns none of Coal") ACORN.regional_co2_results(zdir; upstream=coal)
    @test sum(res.by_component["upstream_co2"].ny_production_t) == 0
end


@testset "adapter: neighbors option, checks" begin
    # timing.json's neighbors option names the Sources, whatever the load outside New York
    @test ACORN.regional_co2_results(write_zonal(mktempdir(); neighbors="sources")).partners[end] == "Sources"
    # Without timing.json, load outside New York means neighbors "nodes"
    @test ACORN.regional_co2_results(write_zonal(mktempdir(); neighbors=nothing)).mode == "nodes"
    # Efficiencies that do not match the stored energy, and NaN emissions, are errors
    dir = write_zonal(mktempdir())
    @test_throws ErrorException ACORN.regional_co2_results(dir; storage_efficiency=Dict("battery" => (0.5, 0.5)))
    @test_throws ErrorException ACORN.regional_co2_results(write_zonal(mktempdir(); co2_ieso_h1=NaN))
    @test_throws ArgumentError ACORN.Convention("x", "territory", 100, false, false, false)
    @test_throws ArgumentError ACORN.Convention("x", "production", 50, false, false, false)
end

# Year folders given as arguments: conservation of each component and the checks on real outputs
for dir in ARGS
    @testset "results: $dir" begin
        res = ACORN.regional_co2_results(dir)
        s = ACORN.co2_summary(res)[1, :]
        for c in ACORN.COMPONENTS
            scale = s["ny_production_$(c)_t"] + sum(res.by_component[c].imported_co2_t) + 1
            @test abs(s["conservation_residual_$(c)_t"]) < 1e-6 * scale
            @test s["unattributed_$(c)_t"] == 0
        end
        @test s.max_balance_residual_mw < 0.1
        @test s.max_storage_energy_residual_mwh < 0.1
        @test ACORN.co2_accounting(res)[1, :convention] == "study"
    end
end
