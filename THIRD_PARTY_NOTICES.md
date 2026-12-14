# Third-party notices

ACORN.jl contains code and data from nygrid2sienna and, through it, from NYgrid. Those parts remain under the
projects' licenses, which are reproduced below.

## nygrid2sienna

[nygrid2sienna](https://github.com/NatLabRockies/nygrid2sienna) translates the NYgrid model into Sienna. ACORN.jl is
a fork of [britols/sienna_ny](https://github.com/britols/sienna_ny), whose first commit (ca57c78) started from
nygrid2sienna's code and data as of nygrid2sienna's commit bdb6c4b. The following come from nygrid2sienna:
- most of `src/parsing_utils.jl` and `src/post_process.jl`, and parts of `src/FULL_SIMULATION.jl`;
- in `runs/test_run/config/grid/`: `hvdc_config.csv`, as nygrid2sienna gives it, and `bus_config.csv`,
  `branch_config.csv`, `interfaceflow_mapping.csv` and `interfaceflow_limits.csv`, since modified;
- `runs/test_run/config/gen/nuclear_config.csv`, since modified;
- `time_series/fuelPriceWeekly_2023.csv`: the columns, the 2019 dates and the fuel-oil prices of nygrid2sienna's
  `Data/fuelPriceWeekly_2019.csv`. Each natural gas column and the coal column were set to one price for all 53
  weeks.

These parts are licensed under nygrid2sienna's license:

```
BSD 3-Clause License

Copyright (c) 2025 Alliance for Sustainable Energy, LLC

Redistribution and use in source and binary forms, with or without
modification, are permitted provided that the following conditions are met:

1. Redistributions of source code must retain the above copyright notice, this
   list of conditions and the following disclaimer.

2. Redistributions in binary form must reproduce the above copyright notice,
   this list of conditions and the following disclaimer in the documentation
   and/or other materials provided with the distribution.

3. Neither the name of the copyright holder nor the names of its
   contributors may be used to endorse or promote products derived from
   this software without specific prior written permission.

THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS"
AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE
DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER OR CONTRIBUTORS BE LIABLE
FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL
DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR
SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER
CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY,
OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
```

## NYgrid

nygrid2sienna's network and generator data come from [NYgrid](https://github.com/AndersonEnergyLab-Cornell/NYgrid),
the New York grid model of the Anderson Energy Lab at Cornell University. NYgrid's README says that it is distributed
under the MIT License. The repository has no license file and gives no copyright line. The MIT License's terms:

```
Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```
