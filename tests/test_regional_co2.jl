# Tests of New York's CO2 attribution (src/regional_co2.jl, src/regional_co2_results.jl): cases computed by hand,
# storage's CO2 stock, and the conservation of CO2. From the repository root:
#
#     julia --project=. tests/test_regional_co2.jl
#
# With results folders (each a year's folder with zonal.nc) as arguments, the test also attributes their CO2 and
# checks conservation:
#
#     julia --project=. tests/test_regional_co2.jl <results dir> [<results dir> ...]
using Test
import ACORN
using ACORN: regional_co2, StorageStock

col(v...) = Float64[v...]
mat(rows...) = permutedims(hcat([Float64.(r) for r in rows]...))   # one row per hour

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
    # stored). Hour 2: discharging 20 MW at 0.9 draws 20/0.9 of the 45 MWh and releases 25 (20/0.9)/45 t; 80 MW of
    # units with no CO2 serve the rest of the 100 MW. Hour 3: the rest of the stock serves part of 100 MW.
    left = 45 - 20 / 0.9
    sto = StorageStock(col(50, 0, 0), col(0, 20, left * 0.9), col(45, left, 0), 0.9, 0.9)
    gen = col(100, 80, 100 - left * 0.9)
    res = regional_co2(gen, col(50, 0, 0), col(50, 100, 100); partners=String[], import_mw=zeros(3, 0),
                       export_mw=zeros(3, 0), partner_intensity=zeros(3, 0), region="NY", storage=[sto])
    released = 25 * (20 / 0.9) / 45
    @test res.origins == ["NY", ACORN.INITIAL_STOCK_ORIGIN]
    @test res.storage_initial_co2_t == zeros(1, 2)
    @test res.storage_charge_co2_t[:, 1, 1] ≈ [25, 0, 0]
    @test res.storage_discharge_co2_t[:, 1, 1] ≈ [0, released, 25 - released]
    @test res.storage_co2_t[:, 1, 1] ≈ [25, 25 - released, 0] atol = 1e-12
    @test res.intensity[:, 1] ≈ [0.5, released / 100, (25 - released) / 100]
    # Each MWh delivered carries the stock's intensity over the discharging efficiency
    @test res.storage_discharge_co2_t[2, 1, 1] / 20 ≈ (25 / 45) / 0.9
    @test sum(res.consumption_co2_t) ≈ 50
    @test maximum(abs, res.balance_residual_mw) < 1e-12
end

@testset "storage at the start" begin
    # 10 MWh stored at the start, all discharged in hour 1 (9 MW at 0.9) beside 100 MW of units at 0.5 t/MWh, serving
    # 109 MW. The stock takes the hour's intensity x with its own discharge at x: x = 50 / (109 - 10).
    sto = StorageStock(col(0), col(9), col(0), 0.9, 0.9)
    res = regional_co2(col(100), col(50), col(109); partners=String[], import_mw=zeros(1, 0), export_mw=zeros(1, 0),
                       partner_intensity=zeros(1, 0), region="NY", storage=[sto])
    x = 50 / 99
    @test res.storage_initial_co2_t[1, :] ≈ [0, 10 * x]
    @test sum(res.intensity[1, :]) ≈ x
    @test res.consumption_co2_t[1, :] ≈ [50, 10 * x]
end

@testset "conservation with partners, exports and storage" begin
    # 48 hours of made-up flows, balanced: the served load is what is left of the supply
    state = UInt64(0x2545F4914F6CDD1D)
    rand01() = (state = state * 0x5851F42D4C957F2D + 0x14057B7EF767814F; Float64(state >> 11) / 2^53)
    T = 48
    gen = [300 * rand01() + 100 for _ in 1:T]
    co2 = gen .* [0.6 * rand01() for _ in 1:T]
    imp = [rand01() < 0.6 ? 80 * rand01() : 0.0 for _ in 1:T, _ in 1:3]
    exp = [imp[t, k] == 0 ? 40 * rand01() : 0.0 for t in 1:T, k in 1:3]
    ρ = [rand01() for _ in 1:T, _ in 1:3]
    ch = [rand01() < 0.5 ? 30 * rand01() : 0.0 for _ in 1:T]
    dis = [ch[t] == 0 ? 25 * rand01() : 0.0 for t in 1:T]
    energy = cumsum(0.92 .* ch .- dis ./ 0.92) .+ 300
    sto = StorageStock(ch, dis, energy, 0.92, 0.92)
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
    @test_throws DimensionMismatch regional_co2(col(1, 1), col(1), col(1); partners=String[], import_mw=zeros(1, 0),
                                                export_mw=zeros(1, 0), partner_intensity=zeros(1, 0))
    @test_throws ArgumentError regional_co2(col(1), col(1), col(1); partners=["A"], import_mw=mat([-1]),
                                            export_mw=mat([0]), partner_intensity=mat([0]))
    @test_throws ArgumentError regional_co2(col(1), col(1), col(1); partners=["NY"], import_mw=mat([0]),
                                            export_mw=mat([0]), partner_intensity=mat([0]), region="NY")
    @test_throws ArgumentError regional_co2(col(1), col(1), col(1); partners=String[], import_mw=zeros(1, 0),
                                            export_mw=zeros(1, 0), partner_intensity=zeros(1, 0),
                                            storage=[StorageStock(col(0), col(0), col(0), 1.5, 0.9)])
end

# Results folders given as arguments: conservation and the checks on real outputs
for dir in ARGS
    @testset "results: $dir" begin
        res = ACORN.regional_co2_results(dir)
        s = ACORN.co2_summary(res)[1, :]
        scale = s.ny_production_co2_t + sum(res.imported_co2_t) + 1
        @test abs(s.conservation_residual_t) < 1e-6 * scale
        @test s.unattributed_co2_t == 0
        @test s.max_balance_residual_mw < 0.1
        @test s.max_storage_energy_residual_mwh < 0.1
    end
end
