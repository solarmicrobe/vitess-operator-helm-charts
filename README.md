# Vitess Operator Helm charts

Unofficial Helm packaging of the [PlanetScale Vitess Operator](https://github.com/planetscale/vitess-operator).

See the [chart README](charts/vitess-operator/README.md) for installation, configuration, upstream sources, and upgrade instructions. The chart installs the operator and CRDs; database clusters are created separately through custom resources.

Run the dependency-free render regression checks with `ruby tests/render.rb` (requires Helm and Ruby).
