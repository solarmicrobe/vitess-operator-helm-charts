#!/usr/bin/env ruby
# No upstream code is executed. All fetched source is addressed by immutable commit.
require 'json'
require 'yaml'
require 'digest'
require 'open3'
require 'time'

module Upstream
  REPOSITORY = 'planetscale/vitess-operator'
  CHART = 'charts/vitess-operator'
  MANIFESTS = %w[operator.yaml role.yaml role_binding.yaml service_account.yaml priority.yaml kustomization.yaml].freeze
  NUMBER = '(?:0|[1-9][0-9]*)'
  PRE_ID = "(?:#{NUMBER}|[0-9]*[A-Za-z-][0-9A-Za-z-]*)"
  VERSION = /\A(#{NUMBER}\.#{NUMBER}\.#{NUMBER})(?:-(#{PRE_ID}(?:\.#{PRE_ID})*))?(?:\+([0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*))?\z/
  TAG = /\Av#{VERSION.source.delete_prefix('\\A').delete_suffix('\\z')}\z/
  def self.assert(condition, message)
    raise message unless condition
  end
  def self.json(value)
    JSON.pretty_generate(value) + "\n"
  end
  def self.safe_documents(source)
    Psych.parse_stream(source).children.map do |doc|
      stream = Psych::Nodes::Stream.new
      stream.children << doc
      YAML.safe_load(stream.to_yaml, aliases: false)
    end
  end
  def self.rbac(source)
    roles = safe_documents(source).compact.to_h { |doc| [doc.dig('metadata', 'name'), doc.fetch('rules')] }
    { 'operator' => roles.fetch('vitess-operator'), 'backup' => roles.fetch('vitess-operator-backup-storage') }
  end
  class GitHub
    def api(path, *args)
      output, error, status = Open3.capture3('gh', 'api', "repos/#{REPOSITORY}/#{path}", *args)
      Upstream.assert(status.success?, "GitHub API failed: #{error}")
      output
    end
    def releases
      JSON.parse(api('releases?per_page=100', '--paginate', '--slurp')).flatten(1)
    end
    def commit(tag)
      Upstream.assert(TAG.match?(tag), 'Unsafe or unsupported upstream tag')
      sha = JSON.parse(api("commits/#{tag}")).fetch('sha')
      Upstream.assert(/\A[0-9a-f]{40}\z/.match?(sha), 'Invalid upstream commit')
      sha
    end
    def names(sha)
      JSON.parse(api("contents/deploy/crds?ref=#{sha}")).map do |entry|
        Upstream.assert(entry['type'] == 'file', 'Manual review required: upstream CRD directory structure changed')
        entry.fetch('name')
      end.sort
    end
    def file(sha, path)
      api("contents/#{path}?ref=#{sha}", '-H', 'Accept: application/vnd.github.raw+json')
    end
  end
  def self.open_update_prs(pages, repository)
    pages.flatten(1).select do |pr|
      pr.dig('head', 'repo', 'full_name') == repository &&
        pr.dig('head', 'ref').to_s.start_with?('automation/upstream-')
    end
  end
  def self.branch_name(tag)
    Release.new(tag)
    "automation/upstream-#{tag}"
  end
  class SemVer
    include Comparable
    attr_reader :core, :prerelease
    def initialize(version)
      match = VERSION.match(version)
      Upstream.assert(match, 'Unsafe or invalid SemVer version')
      @core, @prerelease = match[1], match[2]
    end
    def <=>(other)
      comparison = core.split('.').map(&:to_i) <=> other.core.split('.').map(&:to_i)
      return comparison unless comparison.zero?
      return 0 if prerelease.nil? && other.prerelease.nil?
      return 1 if prerelease.nil?
      return -1 if other.prerelease.nil?
      left, right = prerelease.split('.'), other.prerelease.split('.')
      left.zip(right).each do |a, b|
        return 1 if b.nil?
        next if a == b
        an, bn = /\A[0-9]+\z/.match?(a), /\A[0-9]+\z/.match?(b)
        return an ? -1 : 1 if an != bn
        return an ? a.to_i <=> b.to_i : a <=> b
      end
      left.length <=> right.length
    end
  end
  class Release
    attr_reader :tag, :core, :suffix
    def initialize(tag)
      Upstream.assert(tag.is_a?(String) && TAG.match?(tag), 'Unsafe or unsupported upstream tag')
      @tag = tag
      parsed = SemVer.new(tag.delete_prefix('v'))
      @core = parsed.core
      @suffix = parsed.prerelease&.sub(/\A(alpha|beta|rc)([0-9]+)\z/, '\\1.\\2')
      SemVer.new([core, suffix].compact.join('-')) # Validate normalized numeric identifiers too.
    end
  end
  class Runner
    attr_reader :root, :client, :lock
    def initialize(root, client = GitHub.new)
      @root, @client = File.realpath(root), client
      @lock = read_json('upstream.lock.json')
      Upstream.assert(lock.fetch('repository') == REPOSITORY, 'Locked upstream repository differs from expected source')
      Release.new(lock.fetch('tag'))
      Upstream.assert(/\A[0-9a-f]{40}\z/.match?(lock.fetch('commit')), 'Invalid locked commit')
      lock.fetch('crds').each do |source, dest|
        Upstream.assert(/\Aplanetscale\.com_[a-z]+\.yaml\z/.match?(source) && /\Acustomresourcedefinition-[a-z]+\.planetscale\.com\.yaml\z/.match?(dest), 'Unsafe CRD mapping')
      end
    end
    def path(relative)
      Upstream.assert(!relative.start_with?('/') && !relative.split('/').include?('..'), 'Unsafe output path')
      full = File.join(root, relative)
      cursor = full
      until cursor == root
        Upstream.assert(!File.symlink?(cursor), "Unsafe symlink: #{relative}")
        cursor = File.dirname(cursor)
      end
      full
    end
    def read(relative)
      File.binread(path(relative))
    end
    def read_json(relative)
      JSON.parse(read(relative))
    end
    def hash(bytes)
      Digest::SHA256.hexdigest(bytes)
    end
    def source(sha)
      Upstream.assert(client.names(sha) == lock.fetch('crds').keys.sort, 'Manual review required: upstream CRD set changed')
      files = MANIFESTS.to_h { |name| [name, client.file(sha, "deploy/#{name}")] }
      files.each { |name, bytes| Upstream.assert(hash(bytes) == lock.fetch('manifests').fetch(name), "Manual reconciliation required: deploy/#{name} changed; reconcile custom Helm templates") }
      crds = lock.fetch('crds').to_h do |name, dest|
        bytes = client.file(sha, "deploy/crds/#{name}")
        docs = Upstream.safe_documents(bytes)
        expected_name = name.delete_prefix('planetscale.com_').delete_suffix('.yaml') + '.planetscale.com'
        doc = docs.first
        Upstream.assert(docs.length == 1 && doc.is_a?(Hash) &&
          doc['apiVersion'] == 'apiextensions.k8s.io/v1' && doc['kind'] == 'CustomResourceDefinition' &&
          doc['metadata'].is_a?(Hash) && doc['metadata']['name'] == expected_name,
          "Invalid upstream CRD document or identity: #{name}")
        [dest, bytes] # Retain the exact source bytes after validating their data shape.
      end
      [files, crds]
    end
    def check_current
      Upstream.assert(client.commit(lock.fetch('tag')) == lock.fetch('commit'), 'Upstream tag retargeted: manual review required')
      metadata = YAML.safe_load(read("#{CHART}/Chart.yaml"))
      Upstream.assert(metadata.fetch('appVersion') == lock.fetch('tag'), 'Chart appVersion differs from source lock')
      Upstream.assert(read_json('tests/release-map.json')[metadata.fetch('version')] == lock.fetch('tag'), 'Chart version missing from release map')
      files, crds = source(lock.fetch('commit'))
      expected = read_json("tests/crds-#{lock.fetch('tag')}.sha256.json")
      Upstream.assert(Dir.children(path("#{CHART}/crds")).sort == crds.keys.sort && expected.keys.sort == crds.keys.sort, 'Local CRD set/fixture mismatch')
      crds.each do |name, bytes|
        Upstream.assert(read("#{CHART}/crds/#{name}") == bytes && expected.fetch(name) == hash(bytes), "Live immutable upstream CRD mismatch: #{name}")
      end
      Upstream.assert(read_json("tests/rbac-#{lock.fetch('tag')}.json") == Upstream.rbac(files.fetch('role.yaml')), 'RBAC fixture differs from immutable upstream permissions')
      true
    end
    def next_release
      baseline = [Time.iso8601(lock.fetch('published_at')), lock.fetch('release_id')]
      all_releases = client.releases
      locked_release = all_releases.find { |r| r.fetch('id') == lock.fetch('release_id') }
      Upstream.assert(locked_release && !locked_release.fetch('draft') &&
        locked_release.fetch('tag_name') == lock.fetch('tag') &&
        locked_release.fetch('published_at') == lock.fetch('published_at'),
        'Manual review required: locked release cursor does not match the live GitHub release')
      releases = all_releases.reject { |r| r.fetch('draft') }.select do |r|
        ([Time.iso8601(r.fetch('published_at')), r.fetch('id')] <=> baseline) == 1
      end
      releases.sort_by! { |r| [Time.iso8601(r.fetch('published_at')), r.fetch('id')] }
      releases.first.tap do |r|
        next unless r
        parsed = Release.new(r.fetch('tag_name'))
        Upstream.assert(!r.fetch('prerelease') || parsed.suffix, 'Manual review required: GitHub prerelease has a stable tag')
      end
    end
    def chart_version(tag)
      release = Release.new(tag)
      map = read_json('tests/release-map.json')
      current = YAML.safe_load(read("#{CHART}/Chart.yaml")).fetch('version')
      # Reuse a family's chart minor only if it still produces a strictly newer version.
      families = map.select { |_, app| Release.new(app).core == release.core }.keys
      base = families.last&.split('-')&.first
      candidate = base && [base, release.suffix].compact.join('-')
      if !candidate || map.key?(candidate) || SemVer.new(candidate) <= SemVer.new(current)
        minor = map.keys.map { |v| v.split('.')[1].to_i }.max + 1
        candidate = ["0.#{minor}.0", release.suffix].compact.join('-')
      end
      Upstream.assert(!map.key?(candidate) && SemVer.new(candidate) > SemVer.new(current), 'Chart version would be reused or downgraded')
      candidate
    end
    def prepare(dry_run: false)
      check_current
      release = next_release
      return nil unless release
      tag = release.fetch('tag_name')
      Upstream.assert(/\A[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}\z/.match?(tag), 'Manual review required: upstream tag cannot be used as a Docker image tag')
      sha = client.commit(tag)
      files, crds = source(sha)
      version = chart_version(tag)
      updated_lock = lock.merge('tag' => tag, 'commit' => sha, 'published_at' => release.fetch('published_at'), 'release_id' => release.fetch('id'))
      metadata = read("#{CHART}/Chart.yaml").sub(/^version:.*$/, "version: #{version}").sub(/^appVersion:.*$/, "appVersion: \"#{tag}\"")
      map = read_json('tests/release-map.json').merge(version => tag)
      # Preserve historical mapping rows while refreshing current-version prose everywhere else.
      readme = read("#{CHART}/README.md")
      intro, table, rest = readme.split(/## (?:Stable chart|Chart) snapshots\n(.*?)(?=^## )/m, 2)
      Upstream.assert(table && rest && table.include?('| Chart | Operator |'), 'Missing README release table')
      intro = intro.gsub(lock.fetch('tag'), tag).sub(/Chart \*\*[^*]+\*\*/, "Chart **#{version}**")
      rest = rest.gsub(lock.fetch('tag'), tag)
      table = table.sub(/(\| #{Regexp.escape(YAML.safe_load(read("#{CHART}/Chart.yaml")).fetch('version'))} \| #{Regexp.escape(lock.fetch('tag'))} \|)/, "\\1\n| #{version} | #{tag} |")
      Upstream.assert(table.include?("| #{version} | #{tag} |"), 'Current README mapping missing')
      writes = crds.to_h { |name, bytes| ["#{CHART}/crds/#{name}", bytes] }.merge(
        "#{CHART}/Chart.yaml" => metadata, "#{CHART}/README.md" => intro + "## Chart snapshots\n" + table + rest,
        'tests/release-map.json' => Upstream.json(map), 'upstream.lock.json' => Upstream.json(updated_lock),
        "tests/crds-#{tag}.sha256.json" => Upstream.json(crds.transform_values { |bytes| hash(bytes) }),
        "tests/rbac-#{tag}.json" => Upstream.json(Upstream.rbac(files.fetch('role.yaml'))))
      ["tests/crds-#{tag}.sha256.json", "tests/rbac-#{tag}.json"].each { |name| Upstream.assert(!File.exist?(path(name)), 'Refusing to overwrite an existing release fixture') }
      writes.each_key { |name| path(name) } # Validate every target before any writes.
      unless dry_run
        originals = writes.to_h { |name, _| [name, File.exist?(path(name)) ? read(name) : nil] }
        begin
          writes.each { |name, bytes| File.binwrite(path(name), bytes) }
        rescue StandardError
          originals.each { |name, bytes| bytes ? File.binwrite(path(name), bytes) : File.delete(path(name)) if File.exist?(path(name)) }
          raise
        end
      end
      { 'tag' => tag, 'commit' => sha, 'chart_version' => version, 'dry_run' => dry_run }
    end
  end
end
if $PROGRAM_NAME == __FILE__
  begin
    runner = Upstream::Runner.new(File.expand_path('..', __dir__))
    case ARGV
    when ['check-current']
      runner.check_current
      puts 'Current chart matches immutable upstream source and fixtures.'
    when ['detect']
      runner.check_current
      release = runner.next_release
      if release
        puts "Upstream release available: #{release.fetch('tag_name')}; run ruby scripts/upstream.rb prepare"
        exit 2
      end
      puts 'No new upstream releases.'
    when ['prepare'], ['prepare', '--dry-run']
      result = runner.prepare(dry_run: ARGV.include?('--dry-run'))
      puts(result ? Upstream.json(result) : 'No new upstream releases.')
    else
      abort 'Usage: ruby scripts/upstream.rb check-current|detect|prepare [--dry-run]'
    end
  rescue StandardError => e
    warn e.message
    exit 1
  end
end
