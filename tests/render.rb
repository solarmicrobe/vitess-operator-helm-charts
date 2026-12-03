#!/usr/bin/env ruby
# Requires Helm and Ruby's standard library; run from any directory.
require 'yaml'
require 'json'
require 'digest'
require 'open3'
require 'tempfile'

ROOT = File.expand_path('..', __dir__)
CHART = File.join(ROOT, 'charts/vitess-operator')
METADATA = YAML.load_file(File.join(CHART, 'Chart.yaml'))
APP_VERSION = METADATA.fetch('appVersion')
RELEASES = JSON.parse(File.read(File.join(__dir__, 'release-map.json'))).freeze
def check(condition, message)
  raise message unless condition
end

def unique_keys(node)
  if node.is_a?(Psych::Nodes::Mapping)
    keys = node.children.each_slice(2).map { |key, _| key.value }
    check(keys.uniq == keys, "Duplicate YAML keys: #{keys}")
  end
  node.children&.each { |child| unique_keys(child) } if node.respond_to?(:children)
end

def render(values = {}, namespace: 'operator-test', release: 'regression')
  Tempfile.create(['vitess-values', '.yaml']) do |file|
    file.write(JSON.generate(values)); file.flush
    output, error, status = Open3.capture3('helm', 'template', release, CHART,
                                         '--namespace', namespace, '--include-crds', '-f', file.path)
    check(status.success?, error)
    unique_keys(Psych.parse_stream(output))
    docs = Psych.parse_stream(output).children.map do |doc|
      stream = Psych::Nodes::Stream.new
      stream.children << doc
      YAML.safe_load(stream.to_yaml, aliases: false)
    end.compact
    identities = docs.map { |doc| [doc['apiVersion'], doc['kind'], doc.dig('metadata', 'namespace'), doc.dig('metadata', 'name')] }
    check(identities.uniq == identities, 'Duplicate resource identities')
    docs
  end
end

def deployment(docs)
  docs.find { |doc| doc['kind'] == 'Deployment' }
end

def pod(docs)
  deployment(docs).dig('spec', 'template', 'spec')
end

check(RELEASES[METADATA.fetch('version')] == APP_VERSION, 'Unexpected chart/operator release mapping')
base = render
upstream = JSON.parse(File.read(File.join(__dir__, "rbac-#{APP_VERSION}.json")))
upstream_rules = upstream['operator'].reject { |rule| rule['resources'] == ['namespaces'] }
check(base.find { |doc| doc['kind'] == 'Role' }['rules'] == upstream_rules, 'Namespaced RBAC differs from upstream operator capabilities')
cluster_role = base.find { |doc| doc['kind'] == 'ClusterRole' }
check(cluster_role['rules'] == [{ 'apiGroups' => [''], 'resources' => ['namespaces'], 'resourceNames' => ['operator-test'], 'verbs' => ['get'] }], 'Namespace read access must be restricted')
check(base.count { |doc| doc['kind'] == 'ClusterRoleBinding' } == 1, 'Missing namespace access binding')
check(base.count { |doc| doc['kind'] == 'CustomResourceDefinition' } == 8, 'Expected eight CRDs')
check(base.count { |doc| doc['kind'] == 'PriorityClass' } == 2, 'Expected two PriorityClasses')
check(deployment(base).dig('metadata', 'name') == 'vitess-operator', 'Historic deployment name changed')
check(deployment(base).dig('spec', 'selector', 'matchLabels') == {
  'app.kubernetes.io/name' => 'vitess-operator', 'app.kubernetes.io/instance' => 'regression'
}, 'Historic selector changed')
check(pod(base)['priorityClassName'] == 'vitess-operator-control-plane', 'Default priority reference')
check(pod(base).dig('containers', 0, 'image') == "planetscale/vitess-operator:#{APP_VERSION}", 'Image must stay pinned')
check(pod(base).dig('containers', 0, 'env').size == 5, 'Default environment missing')

[false, true].each do |existing|
  docs = render({ 'priorityClass' => { 'enabled' => false, 'useExisting' => existing } })
  check(docs.none? { |doc| doc['kind'] == 'PriorityClass' }, 'Disabled priority classes created')
  check(!pod(docs).key?('priorityClassName'), 'Disabled priority reference present')
end
[false, true].each do |existing|
  docs = render({ 'priorityClass' => { 'useExisting' => existing,
                                   'vitess' => { 'name' => 'custom-vitess' },
                                   'vitessOperatorControlPlane' => { 'name' => 'custom-control' } } })
  names = docs.select { |doc| doc['kind'] == 'PriorityClass' }.map { |doc| doc.dig('metadata', 'name') }.sort
  check(names == (existing ? [] : %w[custom-control custom-vitess]), 'PriorityClass generation/custom names')
  check(pod(docs)['priorityClassName'] == 'custom-control', 'Custom priority reference ignored')
end

configured = render({
  'podSecurityContext' => { 'fsGroup' => 2000 },
  'securityContext' => { 'allowPrivilegeEscalation' => false, 'capabilities' => { 'drop' => ['ALL'] } },
  'deployment' => { 'envVars' => { 'OPERATOR_NAME' => { 'value' => 'custom' },
                                 'EXTRA' => { 'value' => 'extra' } } },
  'serviceAccount' => { 'create' => false, 'name' => 'existing-account' },
  'labels' => { 'team' => 'database', 'routing' => 'general' },
  'selectorLabels' => { 'routing' => 'specific' },
  'fullnameOverride' => 'custom-operator'
})
check(pod(configured)['securityContext'] == { 'fsGroup' => 2000 }, 'Pod security context placement')
container = pod(configured).fetch('containers').first
check(container['securityContext'] == { 'allowPrivilegeEscalation' => false, 'capabilities' => { 'drop' => ['ALL'] } }, 'Container security context placement')
env = container['env']
check(env.map { |item| item['name'] }.uniq.size == env.size, 'Duplicate environment entries')
check(env.find { |item| item['name'] == 'OPERATOR_NAME' } == { 'name' => 'OPERATOR_NAME', 'value' => 'custom' }, 'Override precedence')
check(env.find { |item| item['name'] == 'WATCH_NAMESPACE' }['value'] == 'operator-test', 'Generated namespace lost')
check(configured.none? { |doc| doc['kind'] == 'ServiceAccount' }, 'Existing service account created')
check(pod(configured)['serviceAccountName'] == 'existing-account', 'ServiceAccount reference')
binding = configured.find { |doc| doc['kind'] == 'RoleBinding' }
check(binding['subjects'].first == { 'kind' => 'ServiceAccount', 'name' => 'existing-account', 'namespace' => 'operator-test' }, 'RoleBinding subject')
check(binding.dig('roleRef', 'name') == 'custom-operator', 'RoleBinding role name')
role = configured.find { |doc| doc['kind'] == 'Role' }
finalizers = role['rules'].find { |rule| rule['resources'] == ['deployments/finalizers'] }
check(finalizers['resourceNames'] == ['custom-operator'], 'Finalizer resource name')
configured.reject { |doc| doc['kind'] == 'CustomResourceDefinition' }.each do |doc|
  check(doc.dig('metadata', 'labels', 'team') == 'database', 'Common labels missing')
  check(doc.dig('metadata', 'labels', 'routing') == 'specific', 'Selector labels must take precedence')
end
check(deployment(configured).dig('spec', 'template', 'metadata', 'labels', 'team') == 'database', 'Pod common labels missing')
selector = deployment(configured).dig('spec', 'selector', 'matchLabels')
labels = deployment(configured).dig('spec', 'template', 'metadata', 'labels')
check(selector.all? { |key, value| labels[key] == value }, 'Selector does not match pods')
check(deployment(configured).dig('metadata', 'name') == 'custom-operator', 'Fullname override ignored')
renamed = render({ 'nameOverride' => 'renamed', 'serviceAccount' => { 'name' => '' } })
check(deployment(renamed).dig('metadata', 'name') == 'renamed', 'Name override ignored')
check(pod(renamed)['serviceAccountName'] == 'renamed', 'Generated service account name')
check(pod(render({ 'serviceAccount' => { 'create' => false, 'name' => '' } }))['serviceAccountName'] == 'default', 'Default service account fallback')
%w[labels selectorLabels].each do |key|
  _, _, status = Open3.capture3('helm', 'template', 'regression', CHART, '--set', "#{key}.app\\.kubernetes\\.io/name=collision")
  check(!status.success?, "Reserved labels accepted in #{key}")
end

# SHA-256 of the exact tagged deploy/crds files, independently recorded from upstream.
pins = JSON.parse(File.read(File.join(__dir__, "crds-#{APP_VERSION}.sha256.json")))
check(Dir.glob(File.join(CHART, 'crds/*.yaml')).size == pins.size, 'Unexpected CRD files')
pins.each do |filename, expected|
  check(Digest::SHA256.file(File.join(CHART, 'crds', filename)).hexdigest == expected, "Upstream CRD mismatch: #{filename}")
end
puts "All render regression checks passed (CRDs pinned to #{APP_VERSION})."

# Watch cache, manager grants, and local fork identities must describe one scope.
scope = { 'namespaceScope' => { 'mode' => 'multiple', 'namespaces' => ['db-a', 'operator-test', 'db-b'] },
          'serviceAccount' => { 'annotations' => { 'identity.example/cloud' => 'backup' } } }
multi = render(scope)
watched = %w[operator-test db-a db-b]
check(pod(multi).dig('containers', 0, 'env').find { |env| env['name'] == 'WATCH_NAMESPACE' }['value'] == watched.join(','), 'Watch set mismatch')
check(multi.select { |doc| doc['kind'] == 'ServiceAccount' }.map { |doc| doc.dig('metadata', 'namespace') }.sort == watched.sort, 'Missing local backup accounts')
multi.select { |doc| doc['kind'] == 'ServiceAccount' }.each do |account|
  check(account.dig('metadata', 'annotations', 'identity.example/cloud') == 'backup', 'Cloud identity annotation lost')
end
watched.each do |namespace|
  role = multi.find { |doc| doc['kind'] == 'Role' && doc.dig('metadata', 'namespace') == namespace && doc.dig('metadata', 'name') == 'vitess-operator' }
  check(role['rules'] == upstream_rules, 'Operator capabilities differ by namespace')
  binding = multi.find { |doc| doc['kind'] == 'RoleBinding' && doc.dig('metadata', 'namespace') == namespace && doc.dig('metadata', 'name') == 'vitess-operator' }
  check(binding['subjects'] == [{ 'kind' => 'ServiceAccount', 'name' => 'vitess-operator', 'namespace' => 'operator-test' }], 'Manager binding targets local backup account')
end
%w[db-a db-b].each do |namespace|
  role = multi.find { |doc| doc['kind'] == 'Role' && doc.dig('metadata', 'namespace') == namespace && doc.dig('metadata', 'name').end_with?('-backup-storage') }
  check(role['rules'] == upstream['backup'], 'Backup capabilities differ from upstream')
  binding = multi.find { |doc| doc['kind'] == 'RoleBinding' && doc.dig('metadata', 'namespace') == namespace && doc.dig('metadata', 'name').end_with?('-backup-storage') }
  check(binding['subjects'] == [{ 'kind' => 'ServiceAccount', 'name' => 'vitess-operator', 'namespace' => namespace }], 'Backup binding must target local account')
end
check(render(scope.merge('serviceAccount' => { 'create' => false, 'name' => 'provided' })).none? { |doc| doc['kind'] == 'ServiceAccount' }, 'Reused backup service accounts created')
check(multi.find { |doc| doc['kind'] == 'ClusterRole' }.dig('rules', 0, 'resourceNames') == watched, 'Namespace reads exceed scope')
other = render({}, namespace: 'other-operator')
check(cluster_role.dig('metadata', 'name') != other.find { |doc| doc['kind'] == 'ClusterRole' }.dig('metadata', 'name'), 'Cross-namespace cluster name collision')
long_names = ['a' * 53, 'a' * 52 + 'b'].map do |namespace|
  render({}, namespace: namespace, release: 'release-name').find { |doc| doc['kind'] == 'ClusterRole' }.dig('metadata', 'name')
end
check(long_names.uniq.size == 2 && long_names.all? { |name| name.size <= 63 }, 'Truncated cluster role collision')
invalid = [
  { 'namespaceScope' => { 'mode' => 'all' } },
  { 'namespaceScope' => { 'mode' => 'multiple', 'namespaces' => [] } },
  { 'namespaceScope' => { 'namespaces' => ['db-a'] } },
  { 'namespaceScope' => { 'mode' => 'multiple', 'namespaces' => 'db-a' } },
  { 'namespaceScope' => { 'mode' => 'multiple', 'namespaces' => ['db-a', 'db-a'] } },
  *['', '*', 'UPPER', 'db_a', 'a,b', '-a', 'a-', 'a' * 64, 7].map { |name| { 'namespaceScope' => { 'mode' => 'multiple', 'namespaces' => [name] } } },
  *%w[envVars defaultEnvVars].map { |key| { 'deployment' => { key => { 'WATCH_NAMESPACE' => { 'value' => 'outside' } } } } }
]
invalid.each do |values|
  Tempfile.create(['invalid-scope', '.yaml']) do |file|
    file.write(JSON.generate(values)); file.flush
    _, error, status = Open3.capture3('helm', 'template', 'regression', CHART, '-f', file.path)
    check(!status.success? && error.match?(/namespaceScope|WATCH_NAMESPACE/), "Invalid scope accepted: #{values}")
  end
end
puts 'All namespace isolation regression checks passed.'
