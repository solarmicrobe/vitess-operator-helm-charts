require 'minitest/autorun'
require 'tmpdir'
require 'fileutils'
require_relative '../scripts/publish_prerelease'

class PublishPrereleaseTest < Minitest::Test
  SHA = 'a' * 40
  class Fake
    attr_reader :calls
    attr_accessor :release, :api_failure, :tag_changed, :index_entry, :build, :pages, :tag_absent
    def initialize
      @calls = []
      @pages = { 'build_type' => 'legacy', 'source' => { 'branch' => 'gh-pages' } }
      @build = { 'commit' => SHA, 'status' => 'built' }
    end
    def call(*args)
      @calls << args
      if args[0..2] == ['gh', 'api', '--include']
        return ['', 'network unavailable', 1] if api_failure
        path = args.last
        value = if path.include?('/releases/tags/')
                  release
                elsif path.end_with?('/pages/builds/latest')
                  build
                elsif path.end_with?('/pages')
                  pages
                elsif path.end_with?('/commits/gh-pages')
                  { 'sha' => SHA }
                else
                  raise "Unexpected API path #{path}"
                end
        return ["HTTP/2.0 404 Not Found\n\n{}", 'HTTP 404', 1] unless value
        return ["HTTP/2.0 200 OK\n\n#{JSON.generate(value)}", '', 0]
      end
      if args.include?('ls-remote')
        return ['', '', 2] if tag_absent
        return ["#{SHA}\trefs/tags/example\n", '', 0]
      end
      return ['', '', 1] if args.include?('diff') && tag_changed
      if args[0..1] == ['helm', 'package']
        File.write(File.join(args.last, 'vitess-operator-0.17.0-rc.1.tgz'), 'archive')
      elsif args[0..2] == ['gh', 'release', 'download']
        File.write(File.join(args.last, 'vitess-operator-0.17.0-rc.1.tgz'), 'archive')
      elsif args.include?('worktree') && args.include?('add')
        dir = args[-2]
        FileUtils.mkdir_p(dir)
        entries = [{ 'version' => '0.16.0', 'digest' => 'stable-digest' }]
        entries << index_entry if index_entry
        File.write(File.join(dir, 'index.yaml'), { 'entries' => { 'vitess-operator' => entries } }.to_yaml)
      elsif args[0..2] == ['helm', 'repo', 'index']
        old = File.read(args[args.index('--merge') + 1])
        File.write(File.join(args[3], 'index.yaml'), old)
      end
      ['', '', 0]
    end
  end

  def setup
    @dir = Dir.mktmpdir
    FileUtils.mkdir_p(File.join(@dir, PrereleasePublisher::CHART))
    chart('0.17.0-rc.1')
    @fake = Fake.new
    @publisher = PrereleasePublisher::Publisher.new(@dir, { 'GITHUB_REPOSITORY' => 'example/charts', 'GITHUB_SHA' => SHA }, @fake)
  end
  def teardown
    FileUtils.remove_entry(@dir)
  end
  def chart(version, name = 'vitess-operator')
    File.write(File.join(@dir, PrereleasePublisher::CHART, 'Chart.yaml'), { 'name' => name, 'version' => version }.to_yaml)
  end
  def calls(*prefix)
    @fake.calls.select { |args| args[0, prefix.length] == prefix }
  end
  def existing(draft = false)
    { 'draft' => draft, 'prerelease' => true, 'assets' => [{ 'name' => 'vitess-operator-0.17.0-rc.1.tgz' }] }
  end
  def test_draft_created_as_prerelease_and_published_with_latest_false
    @publisher.publish
    create = calls('gh', 'release', 'create').fetch(0)
    %w[--draft --prerelease --latest=false].each { |flag| assert_includes create, flag }
    assert_equal SHA, create[create.index('--target') + 1]
    edit = calls('gh', 'release', 'edit').fetch(0)
    %w[--draft=false --prerelease --latest=false].each { |flag| assert_includes edit, flag }
    assert @fake.calls.index(calls('gh', 'release', 'upload').first) < @fake.calls.index(edit)
    assert calls('git', '-C', @dir).any? { |args| args.include?('diff') }
    refute @fake.calls.flatten.include?('--force-with-lease')
    refute @fake.calls.any? { |args| args.include?('push') && args.include?('--force') }
  end
  def test_public_retry_downloads_original_and_never_recreates_or_replaces
    @fake.release = existing
    @fake.index_entry = { 'version' => '0.17.0-rc.1', 'digest' => Digest::SHA256.hexdigest('archive') }
    @publisher.publish
    assert_equal 1, calls('gh', 'release', 'download').length
    assert_empty calls('helm', 'package')
    assert_empty calls('gh', 'release', 'create')
    assert_empty calls('gh', 'release', 'edit')
    assert_empty calls('gh', 'release', 'upload')
    assert_empty calls('helm', 'repo', 'index')
  end
  def test_draft_retry_reuses_uploaded_asset
    @fake.release = existing(true)
    @publisher.publish
    assert_equal 1, calls('gh', 'release', 'download').length
    assert_equal 1, calls('gh', 'release', 'edit').length
    assert_empty calls('helm', 'package')
    assert_empty calls('gh', 'release', 'upload')
  end
  def test_draft_retry_without_tag_reuses_asset_when_target_is_exact_source
    @fake.release = existing(true).merge('target_commitish' => SHA)
    @fake.tag_absent = true
    @publisher.publish
    assert_equal 1, calls('gh', 'release', 'download').length
    assert_equal 1, calls('gh', 'release', 'edit').length
    assert_empty calls('helm', 'package')
    assert_empty calls('gh', 'release', 'upload')
  end
  def test_draft_without_tag_rejects_ambiguous_or_different_source
    @fake.tag_absent = true
    ['main', 'b' * 40].each do |target|
      @fake.release = existing(true).merge('target_commitish' => target)
      assert_raises(RuntimeError) { @publisher.publish }
    end
    assert_empty calls('gh', 'release', 'edit')
    assert_empty calls('gh', 'release', 'upload')
    assert_empty calls('helm', 'repo', 'index')
  end
  def test_public_release_still_requires_tag_even_when_target_matches
    @fake.release = existing.merge('target_commitish' => SHA)
    @fake.tag_absent = true
    assert_raises(RuntimeError) { @publisher.publish }
    assert_empty calls('gh', 'release', 'download')
  end
  def test_tag_source_mismatch_aborts_before_packaging_or_release_changes
    @fake.release = existing
    @fake.tag_changed = true
    assert_raises(RuntimeError) { @publisher.publish }
    assert_empty calls('helm', 'package')
    assert_empty calls('gh', 'release', 'download')
  end
  def test_network_failure_is_not_absence
    @fake.api_failure = true
    assert_raises(RuntimeError) { @publisher.publish }
    assert_empty calls('gh', 'release', 'create')
  end
  def test_stable_and_unsafe_inputs_rejected
    %w[0.17.0 0.17.0-01 0.17.0-rc/1].each do |version|
      chart(version)
      assert_raises(RuntimeError) { @publisher.publish }
    end
    chart('0.17.0-rc.1', '../unsafe')
    assert_raises(RuntimeError) { @publisher.publish }
    assert_raises(RuntimeError) { PrereleasePublisher::Publisher.new(@dir, { 'GITHUB_REPOSITORY' => 'x/y;echo', 'GITHUB_SHA' => SHA }, @fake) }
    assert_raises(RuntimeError) { PrereleasePublisher::Publisher.new(@dir, { 'GITHUB_REPOSITORY' => 'x/y', 'GITHUB_SHA' => '--bad' }, @fake) }
    assert_empty @fake.calls
  end
  def test_semver_metadata_keeps_prerelease_classification
    chart('0.17.0-rc.1+build.4')
    _name, version = PrereleasePublisher.chart(@dir)
    assert_equal 'rc.1', PrereleasePublisher::SEMVER.match(version)[1]
    chart('0.17.0+build.4')
    _name, version = PrereleasePublisher.chart(@dir)
    assert_nil PrereleasePublisher::SEMVER.match(version)[1]
  end
  def test_existing_stable_release_is_not_reused
    @fake.release = existing.merge('prerelease' => false)
    assert_raises(RuntimeError) { @publisher.publish }
    assert_empty calls('gh', 'release', 'edit')
  end
  def test_mismatched_index_archive_is_not_replaced
    @fake.release = existing
    @fake.index_entry = { 'version' => '0.17.0-rc.1', 'digest' => 'different' }
    assert_raises(RuntimeError) { @publisher.publish }
    assert_empty calls('helm', 'repo', 'index')
  end
  def test_pages_refresh_only_when_needed_and_retries_failed_build
    @publisher.refresh_pages
    assert_empty calls('gh', 'api', '--method', 'POST')
    @fake.build['status'] = 'errored'
    @publisher.refresh_pages
    assert_equal 1, calls('gh', 'api', '--method', 'POST').length
  end
  def test_real_helm_merge_keeps_stable_entry_and_correct_prerelease_url
    commands = PrereleasePublisher::Commands.new
    Dir.mktmpdir do |temp|
      source = File.join(temp, 'chart')
      stable, pre = File.join(temp, 'stable'), File.join(temp, 'pre')
      [source, stable, pre].each { |dir| FileUtils.mkdir_p(dir) }
      write_chart = lambda do |version|
        File.write(File.join(source, 'Chart.yaml'), { 'apiVersion' => 'v2', 'name' => 'vitess-operator', 'version' => version }.to_yaml)
      end
      write_chart.call('0.16.0')
      assert_equal 0, commands.call('helm', 'package', source, '--destination', stable).last
      assert_equal 0, commands.call('helm', 'repo', 'index', stable, '--url', 'https://example.test/stable').last
      original = YAML.safe_load(File.read(File.join(stable, 'index.yaml')), permitted_classes: [Time], aliases: false)
      write_chart.call('0.17.0-rc.1')
      assert_equal 0, commands.call('helm', 'package', source, '--destination', pre).last
      url = 'https://github.com/example/charts/releases/download/vitess-operator-0.17.0-rc.1'
      assert_equal 0, commands.call('helm', 'repo', 'index', pre, '--merge', File.join(stable, 'index.yaml'), '--url', url).last
      merged = YAML.safe_load(File.read(File.join(pre, 'index.yaml')), permitted_classes: [Time], aliases: false)
      entries = merged.fetch('entries').fetch('vitess-operator')
      assert_equal original.fetch('entries').fetch('vitess-operator').first, entries.find { |entry| entry['version'] == '0.16.0' }
      assert_equal ["#{url}/vitess-operator-0.17.0-rc.1.tgz"], entries.find { |entry| entry['version'] == '0.17.0-rc.1' }.fetch('urls')
    end
  end
end
