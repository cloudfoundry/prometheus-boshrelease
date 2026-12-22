require 'rspec'
require 'tmpdir'
require_relative '../ci/scripts/bump-binary'

describe BinaryBump do
  let(:root) { File.expand_path('..', __dir__) }
  let(:component) { 'cf_exporter' }

  def upstream_name(component)
    described_class::UPSTREAM_NAMES.fetch(component, component)
  end

  def package_for(component)
    described_class::PACKAGES.fetch(component, component)
  end

  def filename_for(component, version)
    case component
    when 'cadvisor' then "cadvisor-v#{version}-linux-amd64"
    when 'kube_state_metrics_exporter' then "kube-state-metrics_#{version}_Linux_x86_64.tar.gz"
    when 'nginx_prometheus' then "nginx-#{version}.tar.gz"
    when 'pcre2' then "pcre2-#{version}.tar.gz"
    when 'credhub_exporter' then "credhub_exporter_#{version}_linux_amd64.tar.gz"
    when 'cf_exporter', 'firehose_exporter' then "#{component}_#{version}.linux-amd64.tar.gz"
    else "#{component}-#{version}.linux-amd64.tar.gz"
    end
  end

  def with_fixture(component = 'cf_exporter')
    Dir.mktmpdir('binary-bump-test-') do |tmp|
      release_dir = File.join(tmp, 'release')
      FileUtils.mkdir_p(File.join(release_dir, "packages/#{package_for(component)}"))
      FileUtils.mkdir_p(File.join(release_dir, 'config'))
      blob = "#{described_class::BLOB_DIRS.fetch(component, component)}/#{filename_for(component, '2.2.0')}"
      legacy_blob = blob.sub('2.2.0', '2.1.0')
      File.write(File.join(release_dir, "packages/#{package_for(component)}/spec"),
                 YAML.dump('name' => component, 'files' => ['common/utils.sh', blob]))
      File.write(File.join(release_dir, "packages/#{package_for(component)}/packaging"),
                 "tar zxf #{blob} --strip 1 -C ${BOSH_INSTALL_TARGET}/bin\n")
      blob_metadata = { 'size' => 1, 'object_id' => 'fixture-object', 'sha' => "sha256:#{'0' * 64}" }
      blobs = { legacy_blob => blob_metadata, blob => blob_metadata.dup }
      File.write(File.join(release_dir, 'config/blobs.yml'), YAML.dump(blobs))
      blobstore = { 'provider' => 'local', 'options' => { 'blobstore_path' => File.join(tmp, 'blobstore') } }
      File.write(File.join(release_dir, 'config/final.yml'), YAML.dump('final_name' => 'fixture', 'blobstore' => blobstore))
      File.write(File.join(release_dir, 'VERSIONS.md'),
                 "| [#{upstream_name(component)}] | cf | v2.2.0 | |\n| [unrelated_exporter] | cf | v1.0.0 | |\n")
      File.write(File.join(tmp, 'binary'), 'fixture binary')
      archive = File.join(tmp, 'binary.tar.gz')
      stdout, stderr, status = Open3.capture3('tar', '-czf', archive, '-C', tmp, 'binary')
      raise "Fixture tar failed: #{stdout} #{stderr}" unless status.success?

      variables = {
        'GITHUB_OUTPUT' => File.join(tmp, 'output'),
        'GITHUB_SERVER_URL' => 'https://github.com',
        'GITHUB_REPOSITORY' => 'cloudfoundry/prometheus-boshrelease',
        'GITHUB_RUN_ID' => '123',
        'BOSH_CONFIG' => File.join(tmp, 'bosh-config')
      }
      original = variables.to_h { |key, _| [key, ENV[key]] }
      begin
        ENV.update(variables)
        Dir.chdir(release_dir) do
          bump = described_class.new(component, File.join(tmp, 'artifact'))
          yield bump, tmp, archive
        end
      ensure
        original.each { |key, value| ENV[key] = value }
      end
    end
  end

  def release_for(component, version, archive)
    repository = described_class::REPOSITORIES.fetch(component)
    filename = described_class::UNVERSIONED_ASSETS.fetch(component) { filename_for(component, version) }
    {
      'tag_name' => "v#{version}",
      'draft' => false,
      'prerelease' => false,
      'assets' => [{
        'name' => filename,
        'browser_download_url' => "https://github.com/#{repository}/releases/download/v#{version}/#{filename}",
        'size' => File.size(archive),
        'digest' => "sha256:#{Digest::SHA256.file(archive).hexdigest}"
      }]
    }
  end

  def stub_release(bump, release, archive)
    allow(bump).to receive(:command).and_wrap_original do |original, *args|
      case args.first
      when 'gh'
        JSON.generate(release)
      when 'curl'
        FileUtils.cp(archive, args.last)
        ''
      else
        raise 'Updater must not upload blobs' if args.first == 'bosh' && args.include?('upload-blobs')

        original.call(*args)
      end
    end
  end

  def tracked_contents(component)
    %W[config/blobs.yml packages/#{package_for(component)}/spec packages/#{package_for(component)}/packaging VERSIONS.md].to_h do |file|
      [file, File.read(file)]
    end
  end

  def expect_unchanged(before)
    before.each { |path, contents| expect(File.read(path)).to eq(contents), path }
  end

  it 'updates all components using BOSH and preserves unrelated blobs and versions' do
    described_class::REPOSITORIES.each_key do |name|
      with_fixture(name) do |bump, tmp, archive|
        old_blob, old_version = bump.current_blob
        version = '2.2.1'
        before = YAML.safe_load_file('config/blobs.yml')
        version_row_prefix = "| [#{upstream_name(name)}]"
        before_versions = File.readlines('VERSIONS.md')
        stub_release(bump, release_for(name, version, archive), archive)
        expect { bump.run }.to output(/upload required/).to_stdout

        blob = old_blob.sub(old_version, version)
        after = YAML.safe_load_file('config/blobs.yml')
        expect(after.reject { |key, _| key == blob }).to eq(before.reject { |key, _| key == old_blob })
        expect(after.fetch(blob)).to include('size' => File.size(archive), 'sha' => "sha256:#{Digest::SHA256.file(archive).hexdigest}")
        expect(after.fetch(blob)).not_to have_key('object_id')
        expect(YAML.safe_load_file("packages/#{package_for(name)}/spec").fetch('files')).to include(blob)
        expect(File.read("packages/#{package_for(name)}/packaging")).to include(version)
        expect(File.read("packages/#{package_for(name)}/packaging")).not_to include(old_version)
        updated_versions = File.readlines('VERSIONS.md')
        version_row = updated_versions.find { |line| line.start_with?(version_row_prefix) }
        expect(version_row.split('|')[3].strip).to eq("v#{version}")
        expect(updated_versions.reject { |line| line.start_with?(version_row_prefix) }).to eq(
          before_versions.reject { |line| line.start_with?(version_row_prefix) }
        )
        expect(File.read(ENV.fetch('GITHUB_OUTPUT'))).to include("changed=true\n", "artifact_dir=#{tmp}/artifact\n")
        metadata = JSON.parse(File.read(File.join(tmp, 'artifact/metadata.json')))
        expect(metadata).to include('blob' => blob, 'version' => version, 'sha256' => Digest::SHA256.file(archive).hexdigest)
        expect(File.binread(File.join(tmp, 'artifact', File.basename(blob)))).to eq(File.binread(archive))
        expect(File.read(File.join(tmp, 'artifact/pr-body.md'))).to include('DO NOT MERGE', 'Disable')
        expect(bump).to have_received(:command).with('gh', 'api', "repos/#{described_class::REPOSITORIES.fetch(name)}/releases/latest").once
      end
    end
  end

  it 'does not download or change files when already up to date' do
    with_fixture do |bump, tmp, archive|
      before = tracked_contents(component)
      stub_release(bump, release_for(component, bump.current_blob.last, archive), archive)
      expect { bump.run }.to output(/already up to date/).to_stdout
      expect_unchanged(before)
      expect(bump).not_to have_received(:command).with('curl', any_args)
      expect(bump).not_to have_received(:command).with('bosh', any_args)
      expect(File.read(ENV.fetch('GITHUB_OUTPUT'))).to eq("changed=false\n")
      expect(Dir.exist?(File.join(tmp, 'artifact'))).to be(false)
    end
  end

  it 'selects the active firehose blob and rejects downgrades' do
    with_fixture('firehose_exporter') do |bump, _, archive|
      expect(bump.current_blob.last).to eq('2.2.0')
      expect { bump.plan(release_for('firehose_exporter', '2.1.0', archive)) }.to raise_error(RuntimeError, /downgrade/)
    end
  end

  it 'rejects missing or ambiguous assets, invalid tags, drafts, prereleases, and unexpected URLs' do
    with_fixture do |bump, _, archive|
      release = release_for(component, '2.2.1', archive)
      expect { bump.plan(release.merge('assets' => [])) }.to raise_error(RuntimeError, /found 0/)
      expect { bump.plan(release.merge('assets' => release.fetch('assets') * 2)) }.to raise_error(RuntimeError, /found 2/)
      ['null', 'v2.2.1-rc.1', "v2.2.1\nchanged=true"].each do |tag|
        expect { bump.plan(release.merge('tag_name' => tag)) }.to raise_error(RuntimeError, /Unsupported release tag/)
      end
      %w[draft prerelease].each do |key|
        expect { bump.plan(release.merge(key => true)) }.to raise_error(RuntimeError, /published, stable/)
      end
      asset = release.fetch('assets').first.merge('browser_download_url' => 'https://example.com/binary.tar.gz')
      expect { bump.plan(release.merge('assets' => [asset])) }.to raise_error(RuntimeError, /Unexpected release asset URL/)
    end
  end

  it 'accepts a different separator or version prefix in the release asset than in the blob' do
    { 'bosh_exporter' => 'bosh_exporter_2.2.1.linux-amd64.tar.gz',
      'cf_exporter' => 'cf_exporter-2.2.1.linux-amd64.tar.gz',
      'redis_exporter' => 'redis_exporter-v2.2.1.linux-amd64.tar.gz' }.each do |name, filename|
      with_fixture(name) do |bump, _, archive|
        release = release_for(name, '2.2.1', archive)
        release.fetch('assets').first['name'] = filename
        expect(bump.plan(release).fetch('version')).to eq('2.2.1')
      end
    end
  end

  it 'supports packaging that selects the blob with a glob' do
    with_fixture('mongodb_exporter') do |bump, _, archive|
      packaging = "tar -xzf mongodb_exporter/mongodb_exporter-*.tar.gz\n"
      File.write('packages/mongodb_exporter/packaging', packaging)
      stub_release(bump, release_for('mongodb_exporter', '2.2.1', archive), archive)
      expect { bump.run }.to output(/upload required/).to_stdout
      expect(File.read('packages/mongodb_exporter/packaging')).to eq(packaging)
    end
  end

  it 'bumps nginx from a release tag including its source directory and leaves pcre2 alone' do
    with_fixture('nginx_prometheus') do |bump, _, archive|
      File.write('packages/nginx_prometheus/spec',
                 YAML.dump('name' => 'nginx_prometheus', 'files' => %w[nginx/nginx-2.2.0.tar.gz nginx/pcre2-10.49.tar.gz]))
      File.write('packages/nginx_prometheus/packaging',
                 "tar xzf nginx/nginx-2.2.0.tar.gz\ntar xzf nginx/pcre2-10.49.tar.gz\ncd nginx-2.2.0\n")
      release = release_for('nginx_prometheus', '2.2.1', archive).merge('tag_name' => 'release-2.2.1')
      stub_release(bump, release, archive)
      expect { bump.run }.to output(/upload required/).to_stdout
      expect(YAML.safe_load_file('packages/nginx_prometheus/spec').fetch('files')).to eq(
        %w[nginx/nginx-2.2.1.tar.gz nginx/pcre2-10.49.tar.gz]
      )
      expect(File.read('packages/nginx_prometheus/packaging')).to eq(
        "tar xzf nginx/nginx-2.2.1.tar.gz\ntar xzf nginx/pcre2-10.49.tar.gz\ncd nginx-2.2.1\n"
      )
    end
  end

  it 'bumps the two-part pcre2 version in the nginx package and leaves nginx alone' do
    with_fixture('pcre2') do |bump, _, archive|
      [['packages/nginx_prometheus/spec', YAML.dump('files' => %w[nginx/nginx-1.31.9.tar.gz nginx/pcre2-10.49.tar.gz])],
       ['packages/nginx_prometheus/packaging',
        "tar xzf nginx/nginx-1.31.9.tar.gz\ntar xzf nginx/pcre2-10.49.tar.gz\n./configure --with-pcre=pcre2-10.49\n"],
       ['config/blobs.yml', File.read('config/blobs.yml').gsub('pcre2-2.2.0', 'pcre2-10.49')],
       ['VERSIONS.md', "| [pcre2] | prometheus | v10.49 | |\n"]].each { |path, content| File.write(path, content) }
      release = release_for('pcre2', '10.50', archive).merge('tag_name' => 'pcre2-10.50')
      stub_release(bump, release, archive)
      expect { bump.run }.to output(/10.49 -> 10.50/).to_stdout
      expect(YAML.safe_load_file('packages/nginx_prometheus/spec').fetch('files')).to eq(
        %w[nginx/nginx-1.31.9.tar.gz nginx/pcre2-10.50.tar.gz]
      )
      expect(File.read('packages/nginx_prometheus/packaging')).to eq(
        "tar xzf nginx/nginx-1.31.9.tar.gz\ntar xzf nginx/pcre2-10.50.tar.gz\n./configure --with-pcre=pcre2-10.50\n"
      )
      expect(File.read('VERSIONS.md')).to eq("| [pcre2] | prometheus | v10.50 | |\n")
    end
  end

  it 'recognizes the active blob of every component in this release' do
    Dir.chdir(root) do
      described_class::REPOSITORIES.each_key do |name|
        expect { described_class.new(name, File.join(Dir.tmpdir, 'artifact')).current_blob }.not_to raise_error, name
      end
    end
  end

  it 'surfaces API errors without changing files or reporting success' do
    with_fixture do |bump, _, _|
      before = tracked_contents(component)
      allow(bump).to receive(:command).with('gh', 'api', anything).and_raise('GitHub API request failed')
      expect { bump.run }.to raise_error(RuntimeError, /GitHub API request failed/)
      expect_unchanged(before)
      expect(File.exist?(ENV.fetch('GITHUB_OUTPUT'))).to be(false)
    end
  end

  %w[digest size archive].each do |failure|
    it "rejects an invalid #{failure} before modifying the release" do
      with_fixture do |bump, _, archive|
        before = tracked_contents(component)
        File.write(archive, 'not an archive') if failure == 'archive'
        release = release_for(component, '2.2.1', archive)
        asset = release.fetch('assets').first
        asset['digest'] = "sha256:#{'0' * 64}" if failure == 'digest'
        asset['size'] += 1 if failure == 'size'
        stub_release(bump, release, archive)
        errors = { 'digest' => /digest does not match/, 'size' => /size differs/, 'archive' => /tar failed/ }
        error = errors.fetch(failure)
        expect { bump.run }.to raise_error(RuntimeError, error)
        expect_unchanged(before)
        expect(bump).not_to have_received(:command).with('bosh', any_args)
        expect(File.exist?(ENV.fetch('GITHUB_OUTPUT'))).to be(false)
      end
    end
  end

  it 'documents when no upstream digest is available' do
    with_fixture do |bump, tmp, archive|
      release = release_for(component, '2.2.1', archive)
      release.fetch('assets').first.delete('digest')
      stub_release(bump, release, archive)
      expect { bump.run }.to output(/upload required/).to_stdout
      expect(File.read(File.join(tmp, 'artifact/pr-body.md'))).to include('not supplied; SHA256 above is computed locally')
    end
  end

  it 'restores the artifact with BOSH in a clean checkout for manual upload' do
    with_fixture do |bump, tmp, archive|
      stub_release(bump, release_for(component, '2.2.1', archive), archive)
      expect { bump.run }.to output(/upload required/).to_stdout
      blob = JSON.parse(File.read(File.join(tmp, 'artifact/metadata.json'))).fetch('blob')
      binary = File.join(tmp, 'artifact', File.basename(blob))
      %w[blobs .blobs].each { |directory| FileUtils.rm_rf(File.join(Dir.pwd, directory)) }
      stdout, stderr, status = Open3.capture3('bosh', '--non-interactive', '--sha2', 'add-blob', binary, blob)
      expect(status.success?).to be(true), "#{stdout}\n#{stderr}"
      expect(File.binread(File.join('blobs', blob))).to eq(File.binread(binary))
      expect(YAML.safe_load_file('config/blobs.yml').fetch(blob)).not_to have_key('object_id')
    end
  end

  it 'rejects unknown components and artifact paths inside the repository' do
    with_fixture do |_, _, _|
      expect { described_class.new('unknown_binary', '/tmp/artifact') }.to raise_error(KeyError)
      expect { described_class.new('prometheus', '/tmp/artifact') }.to raise_error(KeyError)
      expect { described_class.new(component, 'artifact') }.to raise_error(ArgumentError)
    end
  end

  it 'rejects packaging mismatches before downloading' do
    with_fixture do |bump, _, archive|
      File.write('packages/cf_exporter/packaging', 'tar xzf cf_exporter/wrong.tar.gz')
      before = tracked_contents(component)
      stub_release(bump, release_for(component, '2.2.1', archive), archive)
      expect { bump.run }.to raise_error(RuntimeError, /Packaging does not reference/)
      expect_unchanged(before)
      expect(bump).not_to have_received(:command).with('curl', any_args)
    end
  end

  def load_workflow(file)
    # Psych treats an unquoted YAML 1.1 "on" key as true.
    YAML.safe_load_file(file).transform_keys { |key| key == true ? 'on' : key }
  end

  def expect_configured_workflows(callers)
    workflows = callers.map { |file| load_workflow(file) }
    workflows.select! do |workflow|
      workflow.fetch('jobs').values.any? { |job| job['uses'] == './.github/workflows/bump-binary.yml' }
    end
    components = workflows.map do |workflow|
      expect(workflow.fetch('on')).to have_key('workflow_dispatch')
      expect(workflow.fetch('on').fetch('schedule').length).to eq(1)
      expect(workflow.fetch('permissions')).to eq('contents' => 'write', 'pull-requests' => 'write')
      job = workflow.fetch('jobs').fetch('bump')
      expect(job.fetch('uses')).to eq('./.github/workflows/bump-binary.yml')
      job.fetch('with').fetch('component')
    end
    expect(components).not_to be_empty
    expect(components - described_class::REPOSITORIES.keys).to be_empty
    expect(components.uniq).to eq(components)
    components
  end

  it 'permits a single configured workflow as a supported subset' do
    expect_configured_workflows([File.join(root, '.github/workflows/bump-cf-exporter.yml')])
  end

  it 'preserves unquoted on keys and validates the caller triggers' do
    with_fixture do |_, tmp, _|
      caller = File.join(tmp, 'bump-cf-exporter.yml')
      source = File.read(File.join(root, '.github/workflows/bump-cf-exporter.yml'))
      File.write(caller, source.sub("'on':", 'on:'))
      expect(load_workflow(caller)).to have_key('on')
      expect(load_workflow(caller)).not_to have_key(true)
      expect_configured_workflows([caller])
    end
  end

  it 'ignores unrelated bump workflows with unquoted YAML on keys' do
    with_fixture do |_, tmp, _|
      unrelated = File.join(tmp, 'bump-ruby-version.yml')
      File.write(unrelated, "on:\n  workflow_dispatch:\njobs:\n  ruby:\n    runs-on: ubuntu-latest\n")
      expect_configured_workflows([
        File.join(root, '.github/workflows/bump-cf-exporter.yml'),
        unrelated
      ])
    end
  end

  it 'configures supported workflows and creates drafts after retaining artifacts' do
    callers = Dir.glob(File.join(root, '.github/workflows/bump-*.yml'))
    callers.reject! { |file| File.basename(file) == 'bump-binary.yml' }
    expect(expect_configured_workflows(callers)).to match_array(described_class::REPOSITORIES.keys)
    shared = load_workflow(File.join(root, '.github/workflows/bump-binary.yml'))
    steps = shared.fetch('jobs').fetch('bump').fetch('steps')
    pr = steps.find { |step| step['uses'] == 'peter-evans/create-pull-request@v7' }
    artifact = steps.find { |step| step['uses'] == 'actions/upload-artifact@v4' }
    expect(pr.fetch('with').fetch('draft')).to eq('always-true')
    expect(artifact.fetch('with').fetch('retention-days')).to eq(30)
    expect(steps.index(artifact)).to be < steps.index(pr)
  end
end
