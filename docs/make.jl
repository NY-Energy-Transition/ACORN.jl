# Builds the documentation site with Documenter. From the repository root, with the repository's own environment
# instantiated (julia --project=. -e 'using Pkg; Pkg.instantiate()'):
#
#     julia --project=docs -e 'using Pkg; Pkg.instantiate()'
#     julia --project=docs docs/make.jl
#
# and open docs/build/index.html. The pages stay where they are (README.md, docs/*.md and batch/README.md), so that
# they read the same on GitHub; this script copies them into docs/src, which git ignores, and writes the site to
# docs/build. On GitHub Actions (.github/workflows/docs.yml) it also publishes the site to the gh-pages branch.

# ACORN and its dependencies load from the repository's environment, whose Manifest sets the versions of the Sienna
# packages (Project.toml has no upper bounds on them); Documenter loads from this folder's environment.
pushfirst!(LOAD_PATH, normpath(joinpath(@__DIR__, "..")))

using Documenter
import ACORN

const ROOT = normpath(joinpath(@__DIR__, ".."))
const SRC = joinpath(@__DIR__, "src")

# Each page of the site and the file in the repository it comes from
const COPIED = ["index.md" => "README.md",
                "tutorial.md" => joinpath("docs", "tutorial.md"),
                "running.md" => joinpath("docs", "running.md"),
                "inputs.md" => joinpath("docs", "inputs.md"),
                "options.md" => joinpath("docs", "options.md"),
                "outputs.md" => joinpath("docs", "outputs.md"),
                "batch.md" => joinpath("batch", "README.md"),
                "neighbors.md" => joinpath("docs", "neighbors.md"),
                "package.md" => joinpath("docs", "package.md")]

"""
    escape_dollars(text)

`text` with each `\$` outside code escaped, since Documenter reads a bare `\$` in Markdown as Julia interpolation (as
in \$/MWh) and a pair of them as math. Code spans may run over a line break; a blank line or a code fence ends one.
"""
function escape_dollars(text)
    fenced = in_span = false
    lines = map(split(text, '\n')) do line
        if startswith(lstrip(line), "```")
            fenced = !fenced
            in_span = false
            return line
        end
        fenced && return line
        isempty(strip(line)) && (in_span = false)
        out = IOBuffer()
        for c in line
            c == '`' && (in_span = !in_span)
            c == '$' && !in_span && print(out, '\\')
            print(out, c)
        end
        return String(take!(out))
    end
    return join(lines, '\n')
end

"""
    copy_page(page, source)

Write `source` (a path relative to the repository root) to docs/src/`page`, with its dollar signs escaped
(`escape_dollars`), the README's links to docs/*.md and batch/README.md pointed at their pages, and the site's "Edit
on GitHub" link pointed at `source`.
"""
function copy_page(page, source)
    text = escape_dollars(read(joinpath(ROOT, source), String))
    text = replace(text, r"\]\(docs/([a-z_]+\.md)\)" => s"](\1)", "](batch/README.md)" => "](batch.md)")
    edit = replace(relpath(joinpath(ROOT, source), SRC), '\\' => '/')
    write(joinpath(SRC, page), "```@meta\nEditURL = \"$(edit)\"\n```\n\n", text)
    return
end

const API = """
# API reference

The docstrings of the package `ACORN`. For now the package runs the model script, `src/FULL_SIMULATION.jl`, whose own
functions (building the system, the model's formulations and the output files) are documented in its source files;
[Package design](package.md) sets the order in which they become the package's functions.

## Exported

```@autodocs
Modules = [ACORN]
Private = false
```

## Internal

```@autodocs
Modules = [ACORN]
Public = false
```
"""

rm(SRC; recursive=true, force=true)
mkpath(SRC)
foreach(p -> copy_page(p...), COPIED)
write(joinpath(SRC, "api.md"), API)

makedocs(;
    sitename="ACORN.jl",
    modules=[ACORN],
    format=Documenter.HTML(;
        prettyurls=get(ENV, "CI", nothing) == "true",
        edit_link="main",
    ),
    pages=["Home" => "index.md",
           "Tutorial: the test run" => "tutorial.md",
           "User guide" => ["Running ACORN" => "running.md",
                            "Inputs" => "inputs.md",
                            "Options" => "options.md",
                            "Outputs" => "outputs.md",
                            "Batch runs" => "batch.md"],
           "Design notes" => ["Neighbors as load and generators" => "neighbors.md",
                              "Package design" => "package.md"],
           "API reference" => "api.md"],
)

# makedocs takes the repository for its links from git; deploydocs needs it named
deploydocs(; repo="github.com/acorn-model/ACORN.jl.git", devbranch="main")
