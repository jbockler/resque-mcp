# frozen_string_literal: true

require "bundler/gem_tasks"
require "minitest/test_task"

Minitest::TestTask.create

require "standard/rake"

namespace :rbs do
  desc "Validate the signatures in sig/"
  task :validate do
    sh "bundle", "exec", "rbs", "-I", "sig", "validate"
  end

  desc "Run the test suite with calls checked against the signatures"
  task :test do
    env = {
      "RUBYOPT" => [ENV["RUBYOPT"], "-rrbs/test/setup"].compact.join(" "),
      "RBS_TEST_TARGET" => "Resque::Mcp,Resque::Mcp::*",
      "RBS_TEST_OPT" => "-I sig",
      "RBS_TEST_LOGLEVEL" => "error"
    }
    sh env, "bundle", "exec", "ruby", "-w", "-Ilib:test", "-e", 'Dir["./test/**/*_test.rb"].sort.each { |f| require f }'
  end
end

desc "Check the signatures"
task rbs: %w[rbs:validate rbs:test]

task default: %i[standard rbs]
