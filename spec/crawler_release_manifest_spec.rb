# The shared Crawler workflow writes a per-release manifest beside every index
# zip it changes. The logic is inline (the data-repo checkout has no support
# scripts), so this spec extracts the heredoc and runs it on a fixture pair.
require "digest"
require "json"
require "open3"
require "tmpdir"
require "yaml"

RSpec.describe "crawler workflow: per-release manifest" do
  WORKFLOW = File.expand_path("../.github/workflows/crawler.yml", __dir__)

  def ruby_script
    workflow = YAML.safe_load_file(WORKFLOW, aliases: true)
    step = workflow.dig("jobs", "crawl", "steps")
                   .find { |s| s["name"] == "Release manifests" }
    raise "release manifest step not found" unless step
    match = step["run"].match(/ruby <<'RUBY'\n(.*?)\nRUBY/m)
    raise "release manifest heredoc not found" unless match

    match[1]
  end

  it "records the artifact's address, size, row count and crawl revision" do
    Dir.mktmpdir("release-spec-") do |dir|
      File.write(File.join(dir, "index-v2.yaml"), [{ id: 1 }, { id: 2 }, { id: 3 }].to_yaml)
      File.binwrite(File.join(dir, "index-v2.zip"), "zip bytes")
      File.write(File.join(dir, "release.rb"), ruby_script)

      env = {
        "RELEASE_YAML" => "index-v2.yaml",
        "RELEASE_ZIP" => "index-v2.zip",
        "GITHUB_SHA" => "e7e47000",
        "SOURCE_REVISION" => "abc123",
        "GITHUB_RUN_ID" => "77",
        "GITHUB_REPOSITORY" => "relaton/relaton-data-spec",
      }
      _out, err, status = Open3.capture3(env, "ruby", "release.rb", chdir: dir)
      expect(status).to be_success, err

      manifest = JSON.parse(File.read(File.join(dir, "index-v2.release.json")))
      expect(manifest).to include(
        "version" => 1,
        "index" => "index-v2",
        "sha256" => Digest::SHA256.hexdigest("zip bytes"),
        "bytes" => 9,
        "count" => 3,
        "source_revision" => "abc123",
        "run_id" => "77",
        "repository" => "relaton/relaton-data-spec",
      )
      expect(manifest["generated"]).to match(/\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z\z/)
    end
  end
end

# A manifest describes the zip beside it, so the two travel together: when the
# index yaml is byte-identical the crawl keeps the committed zip, and then the
# committed manifest has to come back with it.
#
# relaton-data-iho runs 51834846212/51837346031 committed the opposite: the
# yaml had not changed, so `git checkout HEAD -- <index>.zip` restored the
# committed zip, while the gem's own `<index>.release.json` — written for the
# zip that run had just built, and staged through `.relaton-fetch-stage.txt` —
# kept that zip's sha256 and size. The commit then recorded 4dc5b0…/1728 beside
# a zip that is b83c75…/1780.
RSpec.describe "crawler workflow: the manifest of an unchanged index" do
  COMMITTED_ZIP = "committed zip bytes"
  REBUILT_ZIP = "zip bytes the crawl built"

  def git(dir, *args)
    out, err, status = Open3.capture3("git", *args, chdir: dir)
    raise "git #{args.join(' ')}: #{err}" unless status.success?

    out.strip
  end

  def manifest_for(zip_bytes, index = "index-v2")
    JSON.pretty_generate(
      "version" => 1,
      "index" => index,
      "sha256" => Digest::SHA256.hexdigest(zip_bytes),
      "bytes" => zip_bytes.bytesize,
    ) + "\n"
  end

  # A data repo after one release: the index, its zip and the manifest that
  # describes that zip, committed together.
  def with_released_index
    Dir.mktmpdir("release-restore-spec-") do |root|
      dir = File.join(root, "repo")
      FileUtils.mkdir_p(dir)
      git(dir, "init", "-q")
      git(dir, "config", "user.email", "spec@example.test")
      git(dir, "config", "user.name", "Spec")
      FileUtils.mkdir_p(File.join(dir, "data"))
      File.write(File.join(dir, "data", "a.yaml"), "---\nid: A\n")
      File.write(File.join(dir, "index-v2.yaml"), "---\n- :id: A\n")
      File.binwrite(File.join(dir, "index-v2.zip"), COMMITTED_ZIP)
      File.write(File.join(dir, "index-v2.release.json"), manifest_for(COMMITTED_ZIP))
      git(dir, "add", "--", "data", "index-v2.yaml", "index-v2.zip", "index-v2.release.json")
      git(dir, "commit", "-qm", "release")
      yield dir
    end
  end

  # What a crawl leaves when the index it wrote is byte-identical: the zip it
  # rebuilt, its own manifest for that zip, and the stage list naming both.
  def crawl_an_identical_index(dir)
    File.binwrite(File.join(dir, "index-v2.zip"), REBUILT_ZIP)
    File.write(File.join(dir, "index-v2.release.json"), manifest_for(REBUILT_ZIP))
    File.write(File.join(dir, ".relaton-fetch-stage.txt"), <<~LIST)
      index-v2.zip
      index-v2.release.json
    LIST

    github_output = File.join(dir, "github_output")
    File.write(github_output, "")
    CrawlerWorkflow.run_step("Diff data", dir,
                             { "${{ inputs.commit-indexes }}" => "true" },
                             "GITHUB_REPOSITORY" => "relaton/relaton-data-iho",
                             "GITHUB_WORKFLOW" => "Crawler",
                             "GITHUB_RUN_ID" => "51834846212",
                             "GITHUB_RUN_ATTEMPT" => "1",
                             "SOURCE_REVISION" => "cafe1234",
                             "CRAWLER_COMMAND" => "bundle exec relaton-fetch iho",
                             "GITHUB_OUTPUT" => github_output)
  end

  it "restores the committed manifest beside the committed zip" do
    with_released_index do |dir|
      crawl_an_identical_index(dir)

      staged_zip = Open3.capture3("git", "show", ":index-v2.zip", chdir: dir).first
      staged_manifest = JSON.parse(
        Open3.capture3("git", "show", ":index-v2.release.json", chdir: dir).first
      )

      expect(staged_zip).to eq(COMMITTED_ZIP)
      expect(staged_manifest).to include(
        "sha256" => Digest::SHA256.hexdigest(COMMITTED_ZIP),
        "bytes" => COMMITTED_ZIP.bytesize,
      )
      # The working tree too: the manifest the gem left described a zip that is
      # in no commit.
      expect(File.binread(File.join(dir, "index-v2.zip"))).to eq(COMMITTED_ZIP)
      expect(File.read(File.join(dir, "index-v2.release.json")))
        .to eq(manifest_for(COMMITTED_ZIP))
    end
  end

  it "commits no manifest while the repo has none to restore" do
    with_released_index do |dir|
      git(dir, "rm", "-q", "--", "index-v2.release.json")
      git(dir, "commit", "-qm", "release without a manifest")

      crawl_an_identical_index(dir)

      expect(git(dir, "diff", "--cached", "--name-only", "--", "index-v2.release.json"))
        .to be_empty
      expect(File.read(File.join(dir, "index-v2.release.json")))
        .to eq(manifest_for(REBUILT_ZIP))
    end
  end

  it "restores the manifest from the commit, or drops it when there is none" do
    # The two branches above, spelled out in the step that runs them: a manifest
    # that is in HEAD comes back, one that is not leaves the index.
    diff_data = CrawlerWorkflow.step("Diff data").fetch("run")

    expect(diff_data).to include('git checkout HEAD -- "${manifest}"')
    expect(diff_data).to include('git rm --cached --quiet -- "${manifest}"')
  end
end
