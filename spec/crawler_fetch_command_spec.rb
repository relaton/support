# The shared Crawler workflow chooses its own fetch command, per repo.
#
# relaton-fetch (the producer gem) replaces one per-repo `crawler.rb` at a time,
# and the cutover for a repo is its Gemfile gaining the `relaton-fetch` line —
# nothing else. That is deliberate: the caller templates under
# cimas-config/gh-actions/data{,-eu}/crawler.yml are byte-identical across the
# fleet and synced by Cimas, so a per-repo `with: fetch-command:` would be
# reverted by the next `cimas sync` in every repo at once, with nothing red.
#
# So the called workflow reads the repo it is running in:
#
#   explicit `fetch-command` input  >  Gemfile has `relaton-fetch`  >  crawler.rb
#
# Every example below runs the real step script (extracted from crawler.yml,
# `${{ }}` expanded the way the runner would) against a throwaway directory,
# with a stub `bundle` on PATH recording what it was asked to execute. Reading
# the YAML would only prove the branches are spelled the same way as the test.
require "open3"
require "tmpdir"
require "yaml"

RSpec.describe "crawler workflow: the relaton-fetch switch" do
  REPO_ROOT = File.expand_path("..", __dir__)

  def workflow
    CrawlerWorkflow.workflow
  end

  def steps
    CrawlerWorkflow.steps
  end

  def step(name)
    CrawlerWorkflow.step(name)
  end

  def inputs
    CrawlerWorkflow.inputs
  end

  # spec_helper's CrawlerWorkflow.run_step: `bash -e`, the step's `env:` block,
  # and ${{ }} replaced the way the runner would.
  def run_step(name, dir, expressions, extra = {})
    CrawlerWorkflow.run_step(name, dir, expressions, extra)
  end

  describe "the `dataset` input" do
    it "is optional, empty by default, and says what it is for" do
      # Empty by default because the slug is derived from the repository name
      # for every relaton-data-* repo; only a crawl repo named otherwise needs
      # to pass it.
      dataset = inputs.fetch("dataset")

      expect(dataset).to include("type" => "string", "required" => false, "default" => "")
      expect(dataset.fetch("description")).to include("relaton-data-<slug>")
      expect(dataset.fetch("description")).to include("rawdata-bipm-metrologia")
    end
  end

  describe "Resolve dataset" do
    def resolve(repository:, dataset: "")
      Dir.mktmpdir("dataset-spec-") do |dir|
        github_env = File.join(dir, "github_env")
        File.write(github_env, "")

        run_step("Resolve dataset", dir,
                 { "${{ inputs.dataset }}" => dataset },
                 "GITHUB_REPOSITORY" => repository, "GITHUB_ENV" => github_env)

        File.read(github_env)
      end
    end

    it "takes the slug from a relaton-data-* repository name" do
      expect(resolve(repository: "relaton/relaton-data-evs")).to eq("dataset=evs\n")
      expect(resolve(repository: "relaton/relaton-data-3gpp")).to eq("dataset=3gpp\n")
    end

    it "keeps a slug that carries the prefix itself" do
      # The prefix is stripped once, not to the last dash: the flavour
      # `itu-r` and any future `x-data-y` keep their names.
      expect(resolve(repository: "relaton/relaton-data-itu-r")).to eq("dataset=itu-r\n")
    end

    it "takes the whole repository name for a repository that is not relaton-data-*" do
      # rawdata-bipm-metrologia: not relaton-data-*, so its name is the
      # dataset argument; relaton-fetch's registry resolves a repo slug as an
      # alias of the adapter's dataset (`repo_slug`), so a scheduled run needs
      # no input. The `dataset` input still overrides (below).
      expect(resolve(repository: "relaton/rawdata-bipm-metrologia"))
        .to eq("dataset=rawdata-bipm-metrologia\n")
      expect(resolve(repository: "relaton/NIST-Tech-Pubs")).to eq("dataset=NIST-Tech-Pubs\n")
    end

    it "lets the input name the dataset, over the derived one" do
      expect(resolve(repository: "relaton/NIST-Tech-Pubs", dataset: "nist-tech-pubs"))
        .to eq("dataset=nist-tech-pubs\n")
      expect(resolve(repository: "relaton/relaton-data-evs", dataset: "other"))
        .to eq("dataset=other\n")
    end

    it "runs before the fetch step, which reads the slug" do
      resolve_step = steps.index { |s| s["name"] == "Resolve dataset" }
      fetch_step = steps.index { |s| s["name"] == "Fetch documents" }

      expect(resolve_step).not_to be_nil
      expect(resolve_step).to be < fetch_step
    end
  end

  describe "Fetch documents" do
    GEMFILE_WITHOUT_FETCH = <<~GEMFILE
      source "https://rubygems.org"

      gem "relaton", "~> 3.1"
      gem "pubid", "~> 0.8"
    GEMFILE

    GEMFILE_WITH_FETCH = GEMFILE_WITHOUT_FETCH +
                         'gem "relaton-fetch", git: "https://github.com/relaton/relaton-fetch.git", ' \
                         'branch: "main"' + "\n"

    # Returns what the stub `bundle` was asked to run, and what the step
    # exported for provenance.json.
    def fetch(gemfile:, fetch_command: "", args: "", secret_args: "", dataset: "evs")
      Dir.mktmpdir("fetch-spec-") do |dir|
        File.write(File.join(dir, "Gemfile"), gemfile)

        bin = File.join(dir, "bin")
        Dir.mkdir(bin)
        stub = File.join(bin, "bundle")
        File.write(stub, <<~SH)
          #!/bin/sh
          printf '%s\\n' "$*" >> "$BUNDLE_RECORD"
        SH
        File.chmod(0o755, stub)

        record = File.join(dir, "record")
        github_env = File.join(dir, "github_env")

        run_step("Fetch documents", dir,
                 {
                   "${{ inputs.fetch-command }}" => fetch_command,
                   "${{ inputs.args }}" => args,
                   "${{ secrets.args }}" => secret_args,
                 },
                 "PATH" => "#{bin}:#{ENV.fetch('PATH')}",
                 "GITHUB_ENV" => github_env,
                 "dataset" => dataset,
                 "BUNDLE_RECORD" => record)

        [File.read(record), File.read(github_env)]
      end
    end

    it "runs the repo's own crawler.rb while its Gemfile has no relaton-fetch" do
      # Every data repo before its cutover: unchanged behaviour, and the reason
      # the default could move without touching a single caller.
      command, provenance = fetch(gemfile: GEMFILE_WITHOUT_FETCH)

      expect(command).to eq("exec ruby crawler.rb\n")
      expect(provenance).to eq("CRAWLER_COMMAND=bundle exec ruby crawler.rb\n")
    end

    it "runs relaton-fetch with the dataset once the Gemfile carries the gem" do
      # THE switch. The Gemfile line is the whole cutover, and reverting it is
      # the rollback.
      command, provenance = fetch(gemfile: GEMFILE_WITH_FETCH)

      expect(command).to eq("exec relaton-fetch evs\n")
      expect(provenance).to eq("CRAWLER_COMMAND=bundle exec relaton-fetch evs\n")
    end

    it "runs relaton-fetch bare when the dataset is empty (defensive)" do
      # Unreachable for a real repository (every name now derives a dataset),
      # but the command builder must not pass an empty positional argument.
      command, _provenance = fetch(gemfile: GEMFILE_WITH_FETCH, dataset: "")

      expect(command).to eq("exec relaton-fetch\n")
    end

    it "passes the args inputs through after either command" do
      # Same trailing text as before the switch, and in the same order: the
      # free-text `args` input first, then the secret.
      command, _provenance = fetch(gemfile: GEMFILE_WITH_FETCH, args: "--limit 5", secret_args: "s3cr3t")
      expect(command).to eq("exec relaton-fetch evs --limit 5 s3cr3t\n")

      command, _provenance = fetch(gemfile: GEMFILE_WITHOUT_FETCH, args: "full")
      expect(command).to eq("exec ruby crawler.rb full\n")
    end

    it "lets an explicit fetch-command override the Gemfile" do
      # The escape hatch: a repo whose adapter turns out broken keeps a way to
      # run the old crawler (or anything else) without reverting the Gemfile in
      # a hurry. This is the one branch a synced caller cannot reach.
      command, provenance = fetch(gemfile: GEMFILE_WITH_FETCH,
                                  fetch_command: "bundle exec ruby crawler.rb")

      expect(command).to eq("exec ruby crawler.rb\n")
      expect(provenance).to eq("CRAWLER_COMMAND=bundle exec ruby crawler.rb\n")
    end

    it "keeps the words of an explicit fetch-command apart" do
      # Word splitting, not a single argument: the command is a command line,
      # exactly as it was when the step interpolated the input directly.
      command, provenance = fetch(gemfile: GEMFILE_WITHOUT_FETCH,
                                  fetch_command: "bundle exec ruby bin/crawl.rb --fast",
                                  args: "--limit 5")

      expect(command).to eq("exec ruby bin/crawl.rb --fast --limit 5\n")
      expect(provenance).to eq("CRAWLER_COMMAND=bundle exec ruby bin/crawl.rb --fast\n")
    end

    it "reads the Gemfile from the checkout, with bundler already set up" do
      # The detection greps a file the job has to have checked out, and either
      # command it picks runs under the repo's own bundle.
      checkout = steps.index { |s| s["uses"].to_s.start_with?("actions/checkout@") }
      setup_ruby = steps.index { |s| s["uses"].to_s.start_with?("ruby/setup-ruby@") }
      fetch_step = steps.index { |s| s["name"] == "Fetch documents" }

      expect(checkout).to be < fetch_step
      expect(setup_ruby).to be < fetch_step
    end
  end

  describe "what provenance.json records" do
    it "is the command that ran, not the input" do
      # CRAWLER_COMMAND used to be `${{ inputs.fetch-command }}`, which was the
      # whole command only while the input carried the command. Now that the
      # step picks one, the input would record an empty string for every
      # relaton-fetch repo — provenance.json would name no crawler at all.
      diff_data = step("Diff data").fetch("run")

      expect(diff_data).not_to include("${{ inputs.fetch-command }}")
      expect(step("Fetch documents").fetch("run")).to include('CRAWLER_COMMAND=')
      expect(step("Fetch documents").fetch("run")).to include('>> "$GITHUB_ENV"')
      expect(diff_data).to include('ENV.fetch("CRAWLER_COMMAND", "")')
    end
  end

  describe "Diff data: what the run staged" do
    # The fixed set the step adds (`index*.yaml`, `data/`, provenance,
    # tombstones) cannot name a dataset's own artifacts. 3gpp's `current.yaml`
    # was still never committed after its cutover for exactly that reason: the
    # file the gem writes so that it *is* committed — `.relaton-fetch-stage.txt`,
    # one repo-relative path per line (relaton-fetch's `commit_paths` and
    # `Context#stage`) — was read by nobody on the workflow side.
    def git(dir, *args)
      out, err, status = Open3.capture3("git", *args, chdir: dir)
      raise "git #{args.join(' ')}: #{err}" unless status.success?

      out.strip
    end

    # A checkout with one committed record, cursor, index and report: the
    # shape a crawl wakes up to.
    def with_checkout
      Dir.mktmpdir("diff-data-spec-") do |root|
        dir = File.join(root, "repo")
        FileUtils.mkdir_p(File.join(dir, "data"))
        git(dir, "init", "-q")
        git(dir, "config", "user.email", "spec@example.test")
        git(dir, "config", "user.name", "Spec")
        File.write(File.join(dir, "data", "a.yaml"), "---\nid: A\n")
        File.write(File.join(dir, "current.yaml"), "---\ndate: 2026-12-20\n")
        File.write(File.join(dir, "index-v2.yaml"), "--- []\n")
        git(dir, "add", "--", "data/a.yaml", "current.yaml", "index-v2.yaml")
        git(dir, "commit", "-qm", "seed")
        yield dir, root
      end
    end

    def diff_data(dir)
      github_output = File.join(dir, "github_output")
      File.write(github_output, "")
      run_step("Diff data", dir,
               { "${{ inputs.commit-indexes }}" => "true" },
               "GITHUB_REPOSITORY" => "relaton/relaton-data-3gpp",
               "GITHUB_WORKFLOW" => "Crawler",
               "GITHUB_RUN_ID" => "4242",
               "GITHUB_RUN_ATTEMPT" => "1",
               "SOURCE_REVISION" => "cafe1234",
               "CRAWLER_COMMAND" => "bundle exec relaton-fetch 3gpp",
               "GITHUB_OUTPUT" => github_output)
    end

    def staged(dir)
      git(dir, "diff", "--cached", "--name-only").split("\n").sort
    end

    it "stages what .relaton-fetch-stage.txt lists, beside the fixed set" do
      with_checkout do |dir, root|
        # What a 3gpp crawl leaves: the record and cursor rewritten, the
        # fetcher's own last-modified stamp, the run's report — and the stage
        # list naming all of them.
        File.write(File.join(dir, "data", "a.yaml"), "---\nid: A2\n")
        File.write(File.join(dir, "current.yaml"), "---\ndate: 2026-12-21\n")
        File.write(File.join(dir, "last_modified.txt"), "2026-12-21\n")
        File.write(File.join(dir, "crawl-report.json"), "{\"version\": 1}\n")
        File.write(File.join(dir, ".relaton-fetch-stage.txt"), <<~LIST)
          data/a.yaml
          current.yaml
          last_modified.txt
          crawl-report.json
          gone.yaml
          /etc/hostname
          ../escape.yaml
        LIST
        File.write(File.join(root, "escape.yaml"), "outside the repository\n")

        diff_data(dir)

        expect(staged(dir)).to include(
          "current.yaml", "last_modified.txt", "crawl-report.json", "data/a.yaml",
        )
        # Missing files, absolute paths and paths that leave the checkout are
        # not staged, and the stage list itself is not an artifact to commit.
        expect(staged(dir)).not_to include("gone.yaml", "escape.yaml",
                                           ".relaton-fetch-stage.txt")
        expect(staged(dir).none? { |path| path.start_with?("/") }).to be(true)
      end
    end

    it "stages the same nothing-extra when there is no stage file, as before" do
      with_checkout do |dir, _root|
        File.write(File.join(dir, "data", "a.yaml"), "---\nid: A2\n")
        File.write(File.join(dir, "crawl-report.json"), "{\"version\": 1}\n")

        diff_data(dir)

        expect(staged(dir)).to eq(%w[crawl-report.json data/a.yaml provenance.json])
      end
    end

    it "commits the cursor 3gpp's caller left uncommitted" do
      with_checkout do |dir, _root|
        File.write(File.join(dir, "current.yaml"), "---\ndate: 2026-12-21\n")
        File.write(File.join(dir, ".relaton-fetch-stage.txt"), "current.yaml\n")

        diff_data(dir)

        expect(git(dir, "diff", "--cached", "--name-only", "--", "current.yaml"))
          .to eq("current.yaml")
      end
    end

    it "commits the report of a run that changed no index and no document" do
      # relaton-data-bsh run 51835225661: the crawl rewrote nothing and wrote
      # only its own report. The skip test ran before the report was staged, and
      # `git diff --name-only HEAD` cannot see an untracked file — so the run
      # committed nothing at all, not even the provenance.json it never got as
      # far as writing.
      with_checkout do |dir, _root|
        File.write(File.join(dir, "crawl-report.json"), "{\"version\": 1}\n")

        diff_data(dir)

        expect(File.read(File.join(dir, "github_output"))).to include("skip_commit=false")
        expect(staged(dir)).to include("crawl-report.json", "provenance.json")
      end
    end

    it "still skips a crawl that produced no new or modified path" do
      # The skip is for a run that has nothing to say. A report byte-identical
      # to the committed one is exactly that, staged or not.
      with_checkout do |dir, _root|
        File.write(File.join(dir, "crawl-report.json"), "{\"version\": 1}\n")
        git(dir, "add", "crawl-report.json")
        git(dir, "commit", "-qm", "report")

        diff_data(dir)

        expect(File.read(File.join(dir, "github_output"))).to include("skip_commit=true")
        expect(File.exist?(File.join(dir, "provenance.json"))).to be(false)
        expect(staged(dir)).to be_empty
      end
    end

    it "reads the skip test after the run's own files are staged" do
      # Order is the fix, so the order is pinned: the stage list and the report
      # go into the index before the test that decides whether to commit.
      script = step("Diff data").fetch("run")

      stage_list = script.index(".relaton-fetch-stage.txt")
      report = script.index("git add crawl-report.json")
      skip_test = script.index("Data not changed. Skip commit")

      expect(stage_list).to be < skip_test
      expect(report).to be < skip_test
    end
  end

  describe "the Cimas caller templates" do
    # No caller decides anything per repo, so no caller can drift: a `with:`
    # value that is right for one repo would be reverted by the next
    # `cimas sync` in the rest. `dataset` is the one input forwarded, and it is
    # forwarded empty: `github.event.inputs.*` is empty on a scheduled run, and
    # the shared workflow then derives the slug from the repository name — every
    # relaton-data-* caller crawls exactly as before. Only a by-hand dispatch on
    # a repo whose name carries no slug (rawdata-bipm-metrologia,
    # NIST-Tech-Pubs) fills it in.
    templates = {
      "data/crawler.yml" => {
        path: File.join(REPO_ROOT, "cimas-config/gh-actions/data/crawler.yml"),
        dispatch_inputs: %w[args dataset],
      },
      "data-eu/crawler.yml" => {
        path: File.join(REPO_ROOT, "cimas-config/gh-actions/data-eu/crawler.yml"),
        # The EU caller's one deliberate extra (spec/data_eu_crawler_template_spec.rb).
        dispatch_inputs: %w[args dataset full],
      },
    }

    templates.each do |name, template|
      it "#{name} still calls the shared workflow and forwards only args and dataset" do
        doc = YAML.safe_load_file(template.fetch(:path))
        # Psych reads the unquoted `on:` key as YAML 1.1 boolean true.
        dispatch_inputs = doc.fetch(true).fetch("workflow_dispatch").fetch("inputs")
        job = doc.fetch("jobs").values.fetch(0)

        expect(job.fetch("uses")).to eq("relaton/support/.github/workflows/crawler.yml@main")
        expect(job.fetch("with").keys).to contain_exactly("args", "dataset")
        expect(dispatch_inputs.keys).to contain_exactly(*template.fetch(:dispatch_inputs))
      end

      it "#{name} forwards the dataset a by-hand dispatch typed, empty otherwise" do
        doc = YAML.safe_load_file(template.fetch(:path))
        job = doc.fetch("jobs").values.fetch(0)
        dataset = doc.fetch(true).fetch("workflow_dispatch").fetch("inputs").fetch("dataset")

        expect(job.fetch("with").fetch("dataset")).to eq("${{ github.event.inputs.dataset }}")
        # Empty by default, never a guessed slug: the shared workflow derives it.
        expect(dataset).to include("required" => false, "default" => "")
        expect(dataset.fetch("description")).to include("relaton-data-*")
      end

      it "#{name} carries no fetch-command of its own" do
        text = File.read(template.fetch(:path))

        expect(text).not_to include("fetch-command")
      end
    end

    it "names the `dataset` input the shared workflow declares" do
      # A forwarded input the called workflow does not declare is a hard
      # workflow-call error in every data repo at once.
      expect(inputs.fetch("dataset")).to include("required" => false, "default" => "")

      templates.each_value do |template|
        forwarded = YAML.safe_load_file(template.fetch(:path)).fetch("jobs").values.fetch(0)
                                             .fetch("with")

        expect(forwarded.fetch("dataset")).to eq("${{ github.event.inputs.dataset }}")
      end
    end

    it "leaves the two templates differing only by the EU `full` checkbox" do
      eu = YAML.safe_load_file(templates.fetch("data-eu/crawler.yml").fetch(:path))
      shared = YAML.safe_load_file(templates.fetch("data/crawler.yml").fetch(:path))
      eu.fetch(true).fetch("workflow_dispatch").fetch("inputs").delete("full")
      eu.fetch("jobs").values.fetch(0).fetch("with").delete("args")
      shared.fetch("jobs").values.fetch(0).fetch("with").delete("args")

      expect(eu).to eq(shared)
    end
  end
end
