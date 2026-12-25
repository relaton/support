require "open3"
require "yaml"

$LOAD_PATH.unshift File.expand_path("../lib", __dir__)

RSpec.configure do |config|
  config.expect_with(:rspec) { |c| c.syntax = :expect }
  config.disable_monkey_patching!
end

# The shared Crawler workflow keeps its logic inline — a data-repo checkout has
# no support scripts — so a spec cannot call a method to exercise it. These
# helpers read the workflow the runner does and run one step's script the way
# the runner runs it. Reading the YAML alone would only prove that branches are
# spelled the way the test expects.
module CrawlerWorkflow
  WORKFLOW = File.expand_path("../.github/workflows/crawler.yml", __dir__)

  class << self
    def workflow
      YAML.safe_load_file(WORKFLOW, aliases: true)
    end

    def steps
      workflow.dig("jobs", "crawl", "steps")
    end

    # Raises when the step is gone: every spec here reads a step by name, and a
    # renamed step must fail the specs that describe it instead of silently
    # testing nothing.
    def step(name)
      steps.find { |s| s["name"] == name } ||
        raise("crawler.yml has no '#{name}' step any more; this spec reads it")
    end

    def inputs
      # Psych reads the unquoted `on:` key as YAML 1.1 boolean true.
      workflow.fetch(true).fetch("workflow_call").fetch("inputs")
    end

    # Runs a step's script the way the runner does: `bash -e`, the step's `env:`
    # block in the environment, and each ${{ }} expression replaced before bash
    # ever sees the text. `extra` carries what the runner would have exported
    # itself — GITHUB_ENV, GITHUB_REPOSITORY, a GITHUB_ENV entry from an earlier
    # step.
    def run_step(name, dir, expressions, extra = {})
      config = step(name)
      env = (config["env"] || {}).each_with_object({}) do |(key, value), hash|
        hash[key] = expressions.fetch(value, value)
      end.merge(extra)

      script = expressions.reduce(config.fetch("run")) do |text, (pattern, replacement)|
        text.gsub(pattern, replacement)
      end
      path = File.join(dir, "step.sh")
      File.write(path, script)

      out, err, status = Open3.capture3(env, "bash", "-e", path, chdir: dir)
      raise "'#{name}' step failed:\n#{out}#{err}" unless status.success?

      out
    end
  end
end
