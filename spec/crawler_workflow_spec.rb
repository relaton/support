# The shared Crawler workflow writes provenance.json and tombstones.yaml for
# every data repo. The logic lives inline in the workflow (the data repo
# checkout has no support scripts), so this spec extracts the heredoc and runs
# it against a throwaway git repo.
require "json"
require "open3"
require "tmpdir"
require "yaml"

RSpec.describe "crawler workflow: provenance and tombstones" do
  WORKFLOW = File.expand_path("../.github/workflows/crawler.yml", __dir__)

  def ruby_script
    workflow = YAML.safe_load_file(WORKFLOW, aliases: true)
    step = workflow.dig("jobs", "crawl", "steps")
                   .find { |s| s["name"] == "Diff data" }
    match = step["run"].match(/ruby <<'RUBY'\n(.*?)\nRUBY/m)
    raise "provenance heredoc not found in the Diff data step" unless match

    match[1]
  end

  def with_repo
    Dir.mktmpdir("crawl-spec-") do |dir|
      git(dir, "init", "-q")
      git(dir, "config", "user.email", "spec@example.test")
      git(dir, "config", "user.name", "Spec")
      FileUtils.mkdir_p(File.join(dir, "data"))
      yield dir
    end
  end

  def git(dir, *args)
    out, err, status = Open3.capture3("git", *args, chdir: dir)
    raise "git #{args.join(' ')}: #{err}" unless status.success?

    out.strip
  end

  def run_script(dir)
    script = File.join(dir, "provenance.rb")
    File.write(script, ruby_script)
    env = {
      "GITHUB_REPOSITORY" => "relaton/relaton-data-spec",
      "GITHUB_WORKFLOW" => "Crawler",
      "GITHUB_RUN_ID" => "4242",
      "GITHUB_RUN_ATTEMPT" => "1",
      "GITHUB_SHA" => "e7e47000",
      "SOURCE_REVISION" => "cafe1234",
      "CRAWLER_COMMAND" => "bundle exec ruby crawler.rb",
    }
    _out, err, status = Open3.capture3(env, "ruby", script, chdir: dir)
    raise "provenance script failed: #{err}" unless status.success?
  end

  def run_diff_data(dir)
    CrawlerWorkflow.run_step("Diff data", dir,
                             { "${{ inputs.commit-indexes }}" => "true" },
                             "GITHUB_OUTPUT" => File.join(dir, "github_output"))
  end

  def staged_changes(dir)
    git(dir, "diff", "--cached", "--name-status", "--no-renames").lines(chomp: true)
  end

  def write_record(dir, name, id)
    File.write(File.join(dir, "data", name), <<~YAML)
      ---
      id: #{id}
      docidentifier:
      - content: #{id} 1
        type: SPEC
        primary: true
    YAML
  end

  def commit_record(dir, name, id)
    write_record(dir, name, id)
    git(dir, "add", "data")
    git(dir, "commit", "-qm", "add #{name}")
  end

  it "records the revision, run and time of the crawl" do
    with_repo do |dir|
      commit_record(dir, "a.yaml", "SPEC1")
      File.delete(File.join(dir, "data", "a.yaml"))

      run_script(dir)

      provenance = JSON.parse(File.read(File.join(dir, "provenance.json")))
      expect(provenance).to include(
        "repository" => "relaton/relaton-data-spec",
        "workflow" => "Crawler",
        "run_id" => "4242",
        "source_revision" => "cafe1234",
        "crawler" => "bundle exec ruby crawler.rb",
      )
      expect(provenance["crawled_at"]).to match(/\A\d{4}-\d{2}-\d{2}T/)
    end
  end

  it "marks a document the crawl no longer produces" do
    with_repo do |dir|
      commit_record(dir, "a.yaml", "SPEC1")
      File.delete(File.join(dir, "data", "a.yaml"))

      run_script(dir)

      tombstones = YAML.safe_load_file(File.join(dir, "tombstones.yaml"))
      expect(tombstones).to contain_exactly(
        a_hash_including("id" => "SPEC1", "file" => "data/a.yaml", "run_id" => "4242"),
      )
    end
  end

  it "keeps an existing tombstone when the document stays gone" do
    with_repo do |dir|
      commit_record(dir, "a.yaml", "SPEC1")
      commit_record(dir, "b.yaml", "SPEC2")
      File.delete(File.join(dir, "data", "a.yaml"))

      run_script(dir)
      # The tombstone is committed as the crawler workflow does before its
      # next run deletes another file.
      git(dir, "add", "data/a.yaml", "tombstones.yaml")
      git(dir, "commit", "-qm", "tombstone")
      File.delete(File.join(dir, "data", "b.yaml"))

      run_script(dir)

      ids = YAML.safe_load_file(File.join(dir, "tombstones.yaml")).map { |t| t["id"] }
      expect(ids).to contain_exactly("SPEC1", "SPEC2")
    end
  end

  it "drops a tombstone when the document is published again" do
    with_repo do |dir|
      commit_record(dir, "a.yaml", "SPEC1")
      File.delete(File.join(dir, "data", "a.yaml"))
      run_script(dir)
      git(dir, "add", "data/a.yaml", "tombstones.yaml")
      git(dir, "commit", "-qm", "tombstone")

      commit_record(dir, "a.yaml", "SPEC1")
      run_script(dir)

      expect(File.exist?(File.join(dir, "tombstones.yaml"))).to be false
    end
  end

  it "stages the deletion of tombstones.yaml when the last tombstone goes away" do
    with_repo do |dir|
      commit_record(dir, "a.yaml", "SPEC1")
      commit_record(dir, "b.yaml", "SPEC2")
      File.delete(File.join(dir, "data", "a.yaml"))
      run_diff_data(dir)
      expect(staged_changes(dir)).to include("A\ttombstones.yaml")
      git(dir, "commit", "-qm", "tombstone")

      write_record(dir, "a.yaml", "SPEC1")
      git(dir, "add", "data")
      run_diff_data(dir)

      expect(staged_changes(dir)).to include("A\tdata/a.yaml", "D\ttombstones.yaml")
    end
  end

  it "stages no tombstones.yaml in a repo that never had one" do
    with_repo do |dir|
      commit_record(dir, "a.yaml", "SPEC1")
      write_record(dir, "a.yaml", "SPEC2")

      run_diff_data(dir)

      expect(staged_changes(dir)).to contain_exactly("M\tdata/a.yaml", "A\tprovenance.json")
    end
  end
end

# relaton-core's DataFetcher#report_errors opens an "Error fetching documents"
# issue through Relaton::Logger::Channels::GhIssue, which reads GITHUB_TOKEN
# from the environment. Without it the crawl log ends with
# `GITHUB_TOKEN is not set!`, and a parse failure reaches only the job log
# (relaton-data-ieee run 45745628639).
RSpec.describe "crawler workflow: fetch step token" do
  it "gives the fetch command the job token as GITHUB_TOKEN" do
    workflow = YAML.safe_load_file(
      File.expand_path("../.github/workflows/crawler.yml", __dir__), aliases: true
    )
    steps = workflow.dig("jobs", "crawl", "steps")
                    .select { |s| s["run"].to_s.include?('"${cmd[@]}" ${{ inputs.args }} ${{ secrets.args }}') }
    expect(steps.size).to eq(1)
    expect(steps.first.fetch("env", {})).to include("GITHUB_TOKEN" => "${{ github.token }}")
  end
end

# The concurrency group queues a second crawl behind the first. GitHub fixes
# github.sha when the event fires, so a bare checkout in the queued run reads
# the commit from before the first crawl pushed, and its push fails
# non-fast-forward (relaton-data-w3c run 49073013768).
RSpec.describe "crawler workflow: queued run" do
  def steps
    YAML.safe_load_file(
      File.expand_path("../.github/workflows/crawler.yml", __dir__), aliases: true
    ).dig("jobs", "crawl", "steps")
  end

  it "checks out the head of the branch when the job starts" do
    checkout = steps.find { |s| s["uses"].to_s.start_with?("actions/checkout@") }
    expect(checkout.fetch("with", {})).to include("ref" => "${{ github.ref }}")
  end

  it "records the checked-out commit before the fetch command runs" do
    record = steps.index { |s| s["run"].to_s.include?('SOURCE_REVISION=$(git rev-parse HEAD)') }
    fetch = steps.index { |s| s["name"] == "Fetch documents" }
    expect(record).not_to be_nil
    expect(fetch).not_to be_nil
    expect(record).to be < fetch
    expect(steps[record]["run"]).to include('>> "$GITHUB_ENV"')
  end
end

RSpec.describe "crawler workflow: push data" do
  def push_script
    YAML.safe_load_file(
      File.expand_path("../.github/workflows/crawler.yml", __dir__), aliases: true
    ).dig("jobs", "crawl", "steps").find { |s| s["name"] == "Push data" }.fetch("run")
  end

  def git(dir, *args)
    out, err, status = Open3.capture3("git", *args, chdir: dir)
    raise "git #{args.join(' ')}: #{err}" unless status.success?

    out.strip
  end

  def clone(origin, dir)
    git(File.dirname(dir), "clone", "-q", "--depth", "1", "file://#{origin}", dir)
    git(dir, "config", "user.email", "spec@example.test")
    git(dir, "config", "user.name", "Spec")
  end

  def commit_file(dir, name, body)
    File.write(File.join(dir, name), body)
    git(dir, "add", name)
    git(dir, "commit", "-qm", "write #{name}")
  end

  def with_crawl
    Dir.mktmpdir("push-spec-") do |root|
      origin = File.join(root, "origin.git")
      git(root, "init", "-q", "--bare", "-b", "main", origin)
      seed = File.join(root, "seed")
      clone(origin, seed)
      commit_file(seed, "README", "seed\n")
      git(seed, "push", "-q", "origin", "HEAD:main")

      crawl = File.join(root, "crawl")
      clone(origin, crawl)
      File.write(File.join(crawl, "data.yaml"), "id: X\n")
      git(crawl, "add", "data.yaml")
      yield origin: origin, seed: seed, crawl: crawl
    end
  end

  def run_push(dir)
    script = File.join(dir, "..", "push.sh")
    File.write(script, push_script)
    Open3.capture2e({ "GITHUB_REF" => "refs/heads/main" }, "bash", "-e", script, chdir: dir)
  end

  it "pushes the crawl when the branch did not move" do
    with_crawl do |repos|
      output, status = run_push(repos[:crawl])

      expect(status).to be_success, output
      expect(git(repos[:origin], "rev-parse", "main")).to eq(git(repos[:crawl], "rev-parse", "HEAD"))
    end
  end

  it "does not push when the crawl staged nothing" do
    with_crawl do |repos|
      git(repos[:crawl], "reset", "-q")
      before = git(repos[:origin], "rev-parse", "main")

      output, status = run_push(repos[:crawl])

      expect(status).to be_success, output
      expect(git(repos[:origin], "rev-parse", "main")).to eq(before)
    end
  end

  it "stops with a clear message when the branch moved during the crawl" do
    with_crawl do |repos|
      commit_file(repos[:seed], "manual", "pushed by hand\n")
      git(repos[:seed], "push", "-q", "origin", "HEAD:main")
      moved = git(repos[:origin], "rev-parse", "main")

      output, status = run_push(repos[:crawl])

      expect(status).not_to be_success
      expect(output).to include("::error::", "moved during the crawl")
      expect(git(repos[:origin], "rev-parse", "main")).to eq(moved)
    end
  end
end
