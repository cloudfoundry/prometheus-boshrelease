#!/usr/bin/env ruby

require 'json'
require 'open-uri'
require 'rubygems/version'

# Updates releases pinned under manifests/ with a https://bosh.io/d/ URL.
class ManifestReleaseBump
  STABLE_VERSION = /\A\d+(?:\.\d+)*\z/
  URL = %r{https://bosh\.io/d/(github\.com/[\w.-]+/[\w.-]+)\?v=}

  def self.files
    Dir.glob('manifests/**/*.yml').sort
  end

  def self.repositories
    files.flat_map { |file| File.read(file).scan(URL).flatten }.uniq.sort
  end

  attr_reader :name

  def initialize(repository)
    raise ArgumentError, "Release is not pinned in manifests: #{repository}" unless self.class.repositories.include?(repository)

    @repository = repository
    @name = File.basename(repository)
  end

  def latest
    releases = fetch_releases.select { |release| STABLE_VERSION.match?(release.fetch('version')) }
    raise "No stable versions found for #{@repository}" if releases.empty?

    release = releases.max_by { |candidate| Gem::Version.new(candidate.fetch('version')) }
    raise "Invalid SHA256 for #{@repository} #{release.fetch('version')}" unless /\A\h{64}\z/.match?(release['sha256'].to_s)

    release
  end

  # Returns the new version and the previous version per changed file.
  def run
    release = latest
    version = release.fetch('version')
    updates = self.class.files.to_h { |file| [file, update(File.read(file), file, version, release.fetch('sha256'))] }
    updates.reject! { |_, (_, old_versions)| old_versions.empty? }
    updates.each { |file, (content, _)| File.write(file, content) }
    [version, updates.transform_values(&:last)]
  end

  private

  def fetch_releases
    JSON.parse(URI.parse("https://bosh.io/api/v1/releases/#{@repository}").read)
  end

  def update(content, file, version, sha256)
    url = "https://bosh.io/d/#{@repository}?v="
    entry = /(version: *"?)([\d.]+)("?\n +url: *"?#{Regexp.escape(url)})\2("?\n +sha1: *"?)(?:sha256:)?\h+(?!\w)/
    unless content.scan(entry).length == content.scan(url).length
      raise "Expected consecutive, matching version, url and sha1 for #{@repository} in #{file}"
    end

    old_versions = []
    updated = content.gsub(entry) do |match|
      version_key, old_version, url_key, sha_key = Regexp.last_match.captures
      next match unless Gem::Version.new(version) > Gem::Version.new(old_version)

      old_versions << old_version
      "#{version_key}#{version}#{url_key}#{version}#{sha_key}sha256:#{sha256}"
    end
    [updated, old_versions]
  end
end

if $PROGRAM_NAME == __FILE__
  outputs =
    case ARGV
    in ['list']
      { 'repositories' => JSON.generate(ManifestReleaseBump.repositories) }
    in ['bump', repository]
      bump = ManifestReleaseBump.new(repository)
      version, changes = bump.run
      summary = changes.map { |file, old_versions| "- `#{file}`: #{old_versions.join(', ')} -> #{version}" }.join("\n")
      puts changes.empty? ? "#{bump.name} is already up to date" : summary
      File.write(ENV.fetch('PR_BODY'), <<~BODY) unless changes.empty?
        Bumps #{bump.name} to #{version}.

        #{summary}

        Version, URL and SHA256 come from [bosh.io](https://bosh.io/releases/#{repository}?all=1). Release notes: https://#{repository}/releases

        No check deploys this manifest. Read the release notes before merging.
      BODY
      { 'changed' => changes.any?, 'name' => bump.name, 'version' => version }
    end
  File.open(ENV.fetch('GITHUB_OUTPUT'), 'a') { |file| outputs.each { |key, value| file.puts("#{key}=#{value}") } }
end
