require 'rspec'
require 'tmpdir'
require 'fileutils'
require 'yaml'
require_relative '../ci/scripts/bump-manifest-releases'

describe ManifestReleaseBump do
  let(:root) { File.expand_path('..', __dir__) }
  let(:repository) { 'github.com/cloudfoundry/bpm-release' }
  let(:sha) { 'b' * 64 }
  let(:manifest) { <<~YAML }
    releases:
    - name: bpm
      version: 1.4.9
      url: https://bosh.io/d/github.com/cloudfoundry/bpm-release?v=1.4.9
      sha1: sha256:#{'a' * 64}
    - name: prometheus
      version: 1.4.9
      url: https://github.com/cloudfoundry/prometheus-boshrelease/releases/download/v1.4.9/prometheus-1.4.9.tgz
      sha1: sha256:#{'a' * 64}
  YAML
  let(:ops_file) { <<~YAML }
    - type: replace
      path: /releases/-
      value:
        name: bpm
        version: "1.4.8"
        url: "https://bosh.io/d/github.com/cloudfoundry/bpm-release?v=1.4.8"
        sha1: #{'a' * 40}
  YAML

  around do |example|
    Dir.mktmpdir do |dir|
      Dir.chdir(dir) do
        FileUtils.mkdir_p('manifests/operators')
        File.write('manifests/prometheus.yml', manifest)
        File.write('manifests/operators/bpm.yml', ops_file)
        example.run
      end
    end
  end

  def bump_with(*versions, sha256: sha)
    bump = described_class.new(repository)
    allow(bump).to receive(:fetch_releases).and_return(versions.map { |version| { 'version' => version, 'sha256' => sha256 } })
    bump
  end

  it 'updates version, url and checksum in manifests and ops files, and nothing else' do
    version, changes = bump_with('1.4.9', '1.4.10', '1.5.0-rc.1').run
    expect(version).to eq('1.4.10')
    expect(changes).to eq('manifests/operators/bpm.yml' => ['1.4.8'], 'manifests/prometheus.yml' => ['1.4.9'])

    expected = { 'version' => '1.4.10', 'url' => "https://bosh.io/d/#{repository}?v=1.4.10", 'sha1' => "sha256:#{sha}" }
    releases = YAML.safe_load_file('manifests/prometheus.yml').fetch('releases')
    expect(releases.first).to eq(expected.merge('name' => 'bpm'))
    expect(releases.last).to eq(YAML.safe_load(manifest).fetch('releases').last)
    expect(YAML.safe_load_file('manifests/operators/bpm.yml').first.fetch('value')).to eq(expected.merge('name' => 'bpm'))
  end

  it 'never downgrades and reports no change when up to date' do
    File.delete('manifests/operators/bpm.yml')
    %w[1.4.9 1.4.8].each { |version| expect(bump_with(version).run.last).to be_empty }
    expect(File.read('manifests/prometheus.yml')).to eq(manifest)
  end

  it 'fails without changing files when an entry or the metadata is unexpected' do
    expect { bump_with('1.4.10', sha256: nil).run }.to raise_error(/Invalid SHA256/)
    expect { bump_with('1.5.0-rc.1').run }.to raise_error(/No stable versions/)
    broken = manifest.sub('version: 1.4.9', 'version: 1.4.7')
    File.write('manifests/prometheus.yml', broken)
    expect { bump_with('1.4.10').run }.to raise_error(/Expected consecutive/)
    expect(File.read('manifests/prometheus.yml')).to eq(broken)
    expect(File.read('manifests/operators/bpm.yml')).to eq(ops_file)
  end

  it 'fails without changing files when a checksum has trailing characters' do
    broken = manifest.sub('a' * 64, "#{'a' * 64}zz")
    File.write('manifests/prometheus.yml', broken)
    expect { bump_with('1.4.10').run }.to raise_error(/Expected consecutive/)
    expect(File.read('manifests/prometheus.yml')).to eq(broken)
  end

  it 'accepts integer-only versions' do
    expect(bump_with('1.4.10', '2').run.first).to eq('2')
  end

  it 'rejects releases that are not pinned to bosh.io' do
    expect(described_class.repositories).to eq([repository])
    expect { described_class.new('github.com/cloudfoundry/prometheus-boshrelease') }.to raise_error(ArgumentError)
  end

  it 'understands every bosh.io entry in the real manifests' do
    Dir.chdir(root) do
      expect(described_class.repositories).not_to be_empty
      described_class.repositories.each do |name|
        bump = described_class.new(name)
        allow(bump).to receive(:fetch_releases).and_return([{ 'version' => '0.0', 'sha256' => sha }])
        expect(bump.run.last).to be_empty
      end
    end
  end
end
