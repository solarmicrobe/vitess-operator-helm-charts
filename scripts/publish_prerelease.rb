#!/usr/bin/env ruby
# Publish prerelease charts without chart-releaser 1.5's stable-release defaults.
require 'yaml'
require 'json'
require 'open3'
require 'tmpdir'
require 'fileutils'
require 'digest'
require 'date'

module PrereleasePublisher
  CHART = 'charts/vitess-operator'.freeze
  SEMVER = /\A(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)(?:-((?:0|[1-9]\d*|\d*[A-Za-z-][0-9A-Za-z-]*)(?:\.(?:0|[1-9]\d*|\d*[A-Za-z-][0-9A-Za-z-]*))*))?(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?\z/

  def self.chart(root)
    data = YAML.safe_load(File.read(File.join(root, CHART, 'Chart.yaml')), aliases: false)
    name, version = data.values_at('name', 'version')
    raise 'Unsafe chart name' unless name.is_a?(String) && name.match?(/\A[a-z0-9]+(?:-[a-z0-9]+)*\z/)
    raise 'Invalid chart SemVer' unless version.is_a?(String) && version.match?(SEMVER)
    [name, version]
  end

  class Commands
    def call(*args)
      out, err, status = Open3.capture3(*args)
      [out, err, status.exitstatus]
    end
  end

  class Publisher
    def initialize(root, env = ENV, commands = Commands.new)
      @root, @commands = File.expand_path(root), commands
      @repo, @sha = env.fetch('GITHUB_REPOSITORY'), env.fetch('GITHUB_SHA')
      raise 'Unsafe repository' unless @repo.match?(/\A[A-Za-z0-9][A-Za-z0-9_.-]*\/[A-Za-z0-9][A-Za-z0-9_.-]*\z/)
      raise 'Invalid source SHA' unless @sha.match?(/\A[0-9a-f]{40}\z/)
    end

    def run(*args)
      out, _err, code = @commands.call(*args)
      raise "#{args.first} operation failed" unless code == 0
      out
    end

    def git(*args)
      run('git', '-C', @root, *args)
    end

    def api(path, missing = false)
      out, err, code = @commands.call('gh', 'api', '--include', "repos/#{@repo}/#{path}")
      # Only an explicit HTTP 404 means absence; authorization/network failures stop publishing.
      return nil if missing && code != 0 && (out + err).match?(/HTTP(?:\/\S+\s+|\s+)404\b/)
      raise 'GitHub API request failed' unless code == 0
      JSON.parse(out.split(/\r?\n\r?\n/, 2).last)
    end

    def verify_tag(tag, release)
      out, _err, code = @commands.call('git', '-C', @root, 'ls-remote', '--exit-code', '--tags', 'origin', "refs/tags/#{tag}")
      if code == 2
        return unless release
        # GitHub can retain a draft before its tag exists. Only an exact source
        # commit proves that draft belongs to this publication attempt.
        return if release.fetch('draft') && release.fetch('target_commitish') == @sha
        raise 'Existing release has no verifiable source tag'
      end
      raise 'Cannot verify release tag' unless code == 0 && !out.empty?
      git('fetch', '--no-tags', 'origin', "refs/tags/#{tag}")
      # A retry may come from a later commit, but its complete chart tree must be identical.
      git('diff', '--exit-code', 'FETCH_HEAD', @sha, '--', CHART)
    end

    def publish
      name, version = PrereleasePublisher.chart(@root)
      raise 'Refusing stable chart in prerelease publisher' unless SEMVER.match(version)[1]
      tag = "#{name}-#{version}"
      asset = "#{tag}.tgz"
      release = api("releases/tags/#{tag}", true)
      verify_tag(tag, release)
      Dir.mktmpdir('chart-prerelease-') do |temp|
        packages = File.join(temp, 'packages')
        FileUtils.mkdir_p(packages)
        archive = File.join(packages, asset)
        if release && !release.fetch('draft')
          raise 'Existing release is not a prerelease' unless release.fetch('prerelease')
          run('gh', 'release', 'download', tag, '--repo', @repo, '--pattern', asset, '--dir', packages)
        else
          # Reuse even a draft's asset if upload succeeded before a previous attempt stopped.
          if release && release.fetch('assets').any? { |entry| entry.fetch('name') == asset }
            run('gh', 'release', 'download', tag, '--repo', @repo, '--pattern', asset, '--dir', packages)
          else
            run('helm', 'package', File.join(@root, CHART), '--destination', packages)
            unless release
              run('gh', 'release', 'create', tag, '--repo', @repo, '--target', @sha,
                  '--title', tag, '--notes', "Helm chart #{version}", '--draft', '--prerelease', '--latest=false')
            end
            run('gh', 'release', 'upload', tag, archive, '--repo', @repo)
          end
          run('gh', 'release', 'edit', tag, '--repo', @repo, '--draft=false', '--prerelease', '--latest=false')
        end
        raise 'Expected release archive missing' unless File.file?(archive)
        update_index(temp, packages, archive, name, version, tag)
      end
    end

    def update_index(temp, packages, archive, name, version, tag)
      git('fetch', '--no-tags', 'origin', 'refs/heads/gh-pages')
      worktree = File.join(temp, 'pages')
      git('worktree', 'add', '--detach', worktree, 'FETCH_HEAD')
      begin
        index = File.join(worktree, 'index.yaml')
        existing = YAML.safe_load(File.read(index), permitted_classes: [Time, Date], aliases: false)
        entry = existing.fetch('entries').fetch(name, []).find { |item| item.fetch('version') == version }
        digest = Digest::SHA256.file(archive).hexdigest
        if entry
          raise 'Published index has a different archive for this version' unless entry.fetch('digest') == digest
          return
        end
        url = "https://github.com/#{@repo}/releases/download/#{tag}"
        run('helm', 'repo', 'index', packages, '--merge', index, '--url', url)
        FileUtils.cp(File.join(packages, 'index.yaml'), index)
        run('git', '-C', worktree, 'add', 'index.yaml')
        run('git', '-C', worktree, 'commit', '-m', "Publish #{tag}")
        run('git', '-C', worktree, 'push', 'origin', 'HEAD:refs/heads/gh-pages')
      ensure
        git('worktree', 'remove', '--force', worktree)
      end
    end

    def refresh_pages
      pages = api('pages')
      raise 'Expected legacy GitHub Pages deployment from gh-pages' unless pages.fetch('build_type') == 'legacy' && pages.fetch('source').fetch('branch') == 'gh-pages'
      head = api('commits/gh-pages').fetch('sha')
      build = api('pages/builds/latest', true)
      return if build && build.fetch('commit') == head && %w[built building queued].include?(build.fetch('status'))
      run('gh', 'api', '--method', 'POST', "repos/#{@repo}/pages/builds")
    end
  end
end

if $PROGRAM_NAME == __FILE__
  begin
    root = File.expand_path('..', __dir__)
    if ARGV == ['--classify']
      _name, version = PrereleasePublisher.chart(root)
      puts "prerelease=#{!PrereleasePublisher::SEMVER.match(version)[1].nil?}"
    else
      publisher = PrereleasePublisher::Publisher.new(root)
      case ARGV
      when [] then publisher.publish
      when ['--refresh-pages'] then publisher.refresh_pages
      else raise 'Usage: publish_prerelease.rb [--classify|--refresh-pages]'
      end
    end
  rescue StandardError => e
    warn "Chart publication stopped: #{e.message}"
    exit 1
  end
end
