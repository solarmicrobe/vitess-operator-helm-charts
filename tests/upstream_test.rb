require 'minitest/autorun'
require 'tmpdir'
require 'fileutils'
require_relative '../scripts/upstream'

class UpstreamTest < Minitest::Test
  ROOT = File.expand_path('..', __dir__)
  class Fake
    attr_accessor :sha, :changed, :extra
    attr_writer :releases
    def initialize(root)
      @root = root
      @releases = []
      @lock = JSON.parse(File.read("#{root}/upstream.lock.json"))
      @sha = @lock.fetch('commit')
      @changed = {}
    end
    def releases
      [{ 'id' => @lock.fetch('release_id'), 'tag_name' => @lock.fetch('tag'),
         'published_at' => @lock.fetch('published_at'), 'draft' => false, 'prerelease' => false }] + @releases
    end
    def commit(_tag); sha; end
    def names(_sha); @lock.fetch('crds').keys.sort + Array(extra); end
    def file(_sha, path)
      return changed[path] if changed.key?(path)
      if path.start_with?('deploy/crds/')
        File.binread("#{@root}/#{Upstream::CHART}/crds/#{@lock.fetch('crds').fetch(File.basename(path))}")
      else
        # Minimal source text is enough for the isolated baseline tests.
        @manifests ||= Upstream::MANIFESTS.to_h { |name| [name, name == 'role.yaml' ? role : "fixture #{name}\n"] }
        @manifests.fetch(File.basename(path))
      end
    end
    def role
      fixture = JSON.parse(File.read("#{@root}/tests/rbac-v2.17.1.json"))
      fixture.map { |key, rules| { 'metadata' => { 'name' => key == 'operator' ? 'vitess-operator' : 'vitess-operator-backup-storage' }, 'rules' => rules }.to_yaml }.join
    end
  end
  def setup
    @dir = Dir.mktmpdir
    %w[charts tests upstream.lock.json].each { |name| FileUtils.cp_r("#{ROOT}/#{name}", @dir) }
    # Build a fixed synthetic baseline so these tests also run on prepared revisions.
    lock_path = "#{@dir}/upstream.lock.json"
    lock = JSON.parse(File.read(lock_path)).merge('tag' => 'v2.17.1', 'commit' => 'a' * 40,
      'published_at' => '2026-09-03T16:04:56Z', 'release_id' => 1)
    File.write(lock_path, Upstream.json(lock))
    chart_path = "#{@dir}/#{Upstream::CHART}/Chart.yaml"
    File.write(chart_path, File.read(chart_path).sub(/^version:.*$/, 'version: 0.16.0').sub(/^appVersion:.*$/, 'appVersion: "v2.17.1"'))
    map_path = "#{@dir}/tests/release-map.json"
    map = JSON.parse(File.read(map_path)).select { |version, _| Upstream::SemVer.new(version) <= Upstream::SemVer.new('0.16.0') }
    File.write(map_path, Upstream.json(map))
    %w[tests/crds-v2.17.2.sha256.json tests/rbac-v2.17.2.json].each { |name| FileUtils.rm_f("#{@dir}/#{name}") }
    pins = lock.fetch('crds').values.to_h { |name| [name, Digest::SHA256.file("#{@dir}/#{Upstream::CHART}/crds/#{name}").hexdigest] }
    File.write("#{@dir}/tests/crds-v2.17.1.sha256.json", Upstream.json(pins))
    @client = Fake.new(@dir)
    lock['manifests'] = Upstream::MANIFESTS.to_h { |name| [name, Digest::SHA256.hexdigest(@client.file('', "deploy/#{name}"))] }
    File.write("#{@dir}/upstream.lock.json", Upstream.json(lock))
    @runner = Upstream::Runner.new(@dir, @client)
  end
  def teardown; FileUtils.remove_entry(@dir); end
  def release(tag = 'v2.17.2', id: 900000001, date: '2026-12-02T18:35:10Z', draft: false)
    { 'tag_name' => tag, 'id' => id, 'published_at' => date, 'draft' => draft, 'prerelease' => tag.include?('-') }
  end
  def snapshot
    Dir["#{@dir}/**/*"].select { |path| File.file?(path) }.to_h { |path| [path, File.binread(path)] }
  end
  def test_current_and_noop
    assert @runner.check_current
    assert_nil @runner.prepare
  end
  def test_chronological_queue_includes_prerelease_backports_and_skips_drafts
    @client.releases = [release('v2.18.0'), release('v2.16.1', date: '2026-10-01T00:00:00Z'), release('v2.18.0-rc1', date: '2026-09-04T00:00:00Z'), release('v9.0.0', draft: true)]
    assert_equal 'v2.18.0-rc1', @runner.next_release.fetch('tag_name')
  end
  def test_same_timestamp_orders_by_id
    @client.releases = [release('v2.17.3', id: 11), release('v2.17.2', id: 10)]
    assert_equal 'v2.17.2', @runner.next_release.fetch('tag_name')
  end
  def test_version_policy
    assert_equal '0.17.0-rc.1', @runner.chart_version('v2.18.0-rc1')
    map = @runner.read_json('tests/release-map.json').merge('0.17.0-rc.1' => 'v2.18.0-rc1')
    File.write("#{@dir}/tests/release-map.json", Upstream.json(map))
    chart = "#{@dir}/#{Upstream::CHART}/Chart.yaml"
    File.write(chart, File.read(chart).sub('version: 0.16.0', 'version: 0.17.0-rc.1'))
    assert_equal '0.17.0', @runner.chart_version('v2.18.0')
    assert_equal '0.17.0-rc.2', @runner.chart_version('v2.18.0-rc2')
    assert_equal '0.18.0', @runner.chart_version('v2.16.1')
    map['0.18.0'] = 'v2.16.1'
    File.write("#{@dir}/tests/release-map.json", Upstream.json(map))
    File.write(chart, File.read(chart).sub('version: 0.17.0-rc.1', 'version: 0.18.0'))
    assert_equal '0.19.0', @runner.chart_version('v2.18.0')
  end
  def test_edited_local_crd_and_edited_fixture_still_fail_live_source
    name = @runner.lock.fetch('crds').values.first
    original = @client.file('', "deploy/crds/#{@runner.lock.fetch('crds').keys.first}")
    @client.changed["deploy/crds/#{@runner.lock.fetch('crds').keys.first}"] = original
    File.write("#{@dir}/#{Upstream::CHART}/crds/#{name}", 'tampered')
    pins = @runner.read_json('tests/crds-v2.17.1.sha256.json').merge(name => Digest::SHA256.hexdigest('tampered'))
    File.write("#{@dir}/tests/crds-v2.17.1.sha256.json", Upstream.json(pins))
    assert_raises(RuntimeError) { @runner.check_current }
  end
  def test_rbac_drift_tag_retarget_and_crd_set_fail
    @client.changed['deploy/role.yaml'] = 'changed'
    assert_match(/Manual reconciliation/, assert_raises(RuntimeError) { @runner.check_current }.message)
    @client.changed.clear
    @client.sha = 'f' * 40
    assert_match(/retargeted/, assert_raises(RuntimeError) { @runner.check_current }.message)
    @client.sha = @runner.lock.fetch('commit')
    @client.extra = 'new.yaml'
    assert_match(/CRD set/, assert_raises(RuntimeError) { @runner.check_current }.message)
  end
  def test_prepare_and_dry_run_preserve_history
    @client.releases = [release]
    before = snapshot
    assert_equal '0.17.0', @runner.prepare(dry_run: true).fetch('chart_version')
    assert_equal before, snapshot
    @runner.prepare
    assert_includes File.read("#{@dir}/#{Upstream::CHART}/README.md"), '| 0.16.0 | v2.17.1 |'
    assert_includes File.read("#{@dir}/#{Upstream::CHART}/README.md"), '| 0.17.0 | v2.17.2 |'
    prepared_readme = File.read("#{@dir}/#{Upstream::CHART}/README.md")
    assert_includes prepared_readme, '## Chart snapshots'
    assert_includes prepared_readme, '/blob/v2.17.2/docs/api.md'
    assert_includes prepared_readme, 'upstream v2.17.2 defaults those workloads'
    assert_includes prepared_readme, 'CRDs to upstream v2.17.2'
    assert_equal 'v2.17.2', JSON.parse(File.read("#{@dir}/upstream.lock.json")).fetch('tag')
  end
  def test_prepare_accepts_new_schema_bytes
    @client.releases = [release]
    original_commit = @client.method(:commit)
    @client.define_singleton_method(:commit) { |tag| tag == 'v2.17.2' ? 'b' * 40 : original_commit.call(tag) }
    original_file = @client.method(:file)
    @client.define_singleton_method(:file) { |sha, path| original_file.call(sha, path) + (sha == 'b' * 40 && path.include?('/crds/') ? "\n# schema update\n" : '') }
    @runner.prepare
    assert_includes File.read(Dir["#{@dir}/#{Upstream::CHART}/crds/*"].first), '# schema update'
  end
  def test_hostile_tags_and_symlink_fail_without_writes
    @client.releases = [release('../../evil')]
    before = snapshot
    assert_raises(RuntimeError) { @runner.prepare }
    assert_equal before, snapshot
    @client.releases = [release]
    fixture = "#{@dir}/tests/crds-v2.17.2.sha256.json"
    File.symlink('/private/tmp/no-write', fixture)
    before = snapshot
    assert_raises(RuntimeError) { @runner.prepare }
    assert_equal before, snapshot
  end
  def test_existing_fixture_does_not_get_overwritten
    @client.releases = [release]
    File.write("#{@dir}/tests/rbac-v2.17.2.json", '{}')
    before = snapshot
    assert_raises(RuntimeError) { @runner.prepare }
    assert_equal before, snapshot
  end
  def test_rbac_fixture_tampering_fails_live_permissions
    original_role = @client.role
    File.write("#{@dir}/tests/rbac-v2.17.1.json", '{}')
    @client.changed['deploy/role.yaml'] = original_role
    assert_raises(RuntimeError) { @runner.check_current }
  end
  def test_next_manifest_change_is_transactional
    @client.releases = [release]
    original_commit = @client.method(:commit)
    @client.define_singleton_method(:commit) { |tag| tag == 'v2.17.2' ? 'b' * 40 : original_commit.call(tag) }
    original_file = @client.method(:file)
    @client.define_singleton_method(:file) { |sha, path| sha == 'b' * 40 && path == 'deploy/role.yaml' ? 'changed permissions' : original_file.call(sha, path) }
    before = snapshot
    assert_match(/Manual reconciliation/, assert_raises(RuntimeError) { @runner.prepare }.message)
    assert_equal before, snapshot
  end
  def test_write_failure_restores_original_files
    @client.releases = [release]
    before = snapshot
    original_write = File.method(:binwrite)
    count = 0
    writer = lambda do |*args|
      count += 1
      raise IOError, 'simulated disk failure' if count == 3
      original_write.call(*args)
    end
    File.stub(:binwrite, writer) { assert_raises(IOError) { @runner.prepare } }
    assert_equal before, snapshot
  end
  def test_semver_prerelease_identifiers_and_precedence
    %w[v2.18.0-preview.1 v2.18.0-dev.2026 v2.18.0-1 v2.18.0-alpha-beta.1 v2.18.0-rc.2+build.001].each do |tag|
      assert Upstream::Release.new(tag)
    end
    assert_equal 'rc.1', Upstream::Release.new('v2.18.0-rc1').suffix
    %w[v02.18.0 v2.018.0 v2.18.00 v2.18.0-01 v2.18.0-rc.01 v2.18.0-rc01 v2.18.0-preview..1 v2.18.0-../../evil].each do |tag|
      assert_raises(RuntimeError) { Upstream::Release.new(tag) }
    end
    ordered = %w[0.17.0-1 0.17.0-alpha 0.17.0-alpha.1 0.17.0-alpha.beta 0.17.0-beta 0.17.0-rc.2 0.17.0-rc.10 0.17.0]
    ordered.each_cons(2) { |a, b| assert_operator Upstream::SemVer.new(a), :<, Upstream::SemVer.new(b) }
    assert_equal Upstream::SemVer.new('0.17.0+one'), Upstream::SemVer.new('0.17.0+two')
    assert_equal '0.17.0-preview.1', @runner.chart_version('v2.18.0-preview.1')
    assert_equal '0.17.0-1', @runner.chart_version('v2.18.0-1')
  end
  def test_github_prerelease_cannot_silently_prepare_a_stable_chart
    @client.releases = [release.merge('prerelease' => true)]
    before = snapshot
    assert_match(/GitHub prerelease has a stable tag/, assert_raises(RuntimeError) { @runner.prepare }.message)
    assert_equal before, snapshot
  end
  def test_lock_rejects_other_upstream_repository
    lock = @runner.lock.merge('repository' => 'hostile/other')
    File.write("#{@dir}/upstream.lock.json", Upstream.json(lock))
    assert_raises(RuntimeError) { Upstream::Runner.new(@dir, @client) }
  end
  def test_source_crds_are_validated_as_safe_single_documents_before_writing
    @client.releases = [release]
    original_commit = @client.method(:commit)
    @client.define_singleton_method(:commit) { |tag| tag == 'v2.17.2' ? 'b' * 40 : original_commit.call(tag) }
    original_file = @client.method(:file)
    source_name = @runner.lock.fetch('crds').keys.first
    source_path = "deploy/crds/#{source_name}"
    original = original_file.call('', source_path)
    name = source_name.delete_prefix('planetscale.com_').delete_suffix('.yaml') + '.planetscale.com'
    base = { 'apiVersion' => 'apiextensions.k8s.io/v1', 'kind' => 'CustomResourceDefinition', 'metadata' => { 'name' => name } }
    invalid = [
      "--- !ruby/object:Object {}\n",
      base.to_yaml + "---\nmalicious: second document\n",
      base.merge('kind' => 'Role').to_yaml,
      base.merge('apiVersion' => 'wrong/v1').to_yaml,
      base.merge('metadata' => { 'name' => 'wrong.planetscale.com' }).to_yaml,
      base.to_yaml + "spec: &anchor {}\ncopy: *anchor\n"
    ]
    invalid.each do |payload|
      @client.define_singleton_method(:file) { |sha, path| sha == 'b' * 40 && path == source_path ? payload : original_file.call(sha, path) }
      before = snapshot
      assert_raises(StandardError) { @runner.prepare }
      assert_equal before, snapshot
    end
    assert_equal original, @runner.source(@runner.lock.fetch('commit')).last.fetch(@runner.lock.fetch('crds').fetch(source_name))
  end
  def test_release_branches_are_deterministic_distinct_and_path_safe
    assert_equal 'automation/upstream-v2.17.2', Upstream.branch_name('v2.17.2')
    assert_equal 'automation/upstream-v2.18.0-preview.1', Upstream.branch_name('v2.18.0-preview.1')
    refute_equal Upstream.branch_name('v2.17.2'), Upstream.branch_name('v2.17.3')
    ["v2.17.2\nbranch=evil", 'v2.17.2/evil', '../../evil'].each do |tag|
      assert_raises(RuntimeError) { Upstream.branch_name(tag) }
    end
  end
  def test_build_metadata_release_stops_before_preparation_writes
    @client.releases = [release('v2.17.2+build.1')]
    assert_equal 'v2.17.2+build.1', @runner.next_release.fetch('tag_name')
    before = snapshot
    assert_match(/Docker image tag/, assert_raises(RuntimeError) { @runner.prepare }.message)
    assert_equal before, snapshot
  end
  def test_cursor_must_match_live_release
    baseline = @client.releases.first
    [baseline.merge('id' => 2), baseline.merge('tag_name' => 'v2.17.0'),
     baseline.merge('published_at' => '2026-09-04T00:00:00Z')].each do |wrong|
      @client.define_singleton_method(:releases) { [wrong] }
      assert_match(/locked release cursor/, assert_raises(RuntimeError) { @runner.next_release }.message)
    end
  end
  def test_open_update_prs_checks_all_pages_and_only_reserved_same_repo_heads
    repo = 'solarmicrobe/vitess-operator-helm-charts'
    pr = ->(number, owner, ref) { { 'number' => number, 'head' => { 'repo' => { 'full_name' => owner }, 'ref' => ref } } }
    pages = [
      [pr.call(1, repo, 'feature/other'), pr.call(2, 'someone/fork', 'automation/upstream-v2.17.2')],
      [pr.call(3, repo, 'automation/upstream-v2.17.2'), pr.call(4, repo, 'automation/upstream-v2.18.0-rc1')],
      [{ 'number' => 5, 'head' => { 'repo' => nil, 'ref' => 'automation/upstream-deleted-fork' } }]
    ]
    assert_equal [3, 4], Upstream.open_update_prs(pages, repo).map { |item| item.fetch('number') }
    assert_empty Upstream.open_update_prs([[]], repo)
  end
  def test_github_client_requests_all_pages
    client = Upstream::GitHub.new
    client.define_singleton_method(:api) do |path, *args|
      raise unless path == 'releases?per_page=100' && args == ['--paginate', '--slurp']
      '[[{"id":1}],[{"id":2}]]'
    end
    assert_equal [1, 2], client.releases.map { |r| r['id'] }
  end
end
