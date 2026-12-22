# frozen_string_literal: true

require "test_helper"

module Resque
  module Mcp
    class EndpointTest < ActionDispatch::IntegrationTest
      include ResqueTestHelpers
      include McpRequestHelpers

      def test_initialize_handshake_returns_server_info
        post_initialize

        assert_response :ok
        result = response.parsed_body.fetch("result")
        assert_equal "resque-mcp", result.dig("serverInfo", "name")
        assert_equal Resque::Mcp::VERSION, result.dig("serverInfo", "version")
      end

      def test_tools_list_names_the_registered_tools
        post_jsonrpc(method: "tools/list")

        assert_response :ok
        tools = response.parsed_body.dig("result", "tools")
        assert_equal ["clear_failure", "get_failure", "list_failures", "overview", "queue_stats", "retry_failure", "worker_stats"],
          tools.map { |t| t["name"] }.sort
        %w[retry_failure clear_failure].each do |name|
          tool = tools.find { |t| t["name"] == name }
          assert_equal true, tool.dig("annotations", "destructiveHint"), name
          assert_equal false, tool.dig("annotations", "idempotentHint"), name
          assert_equal ["failure_id"], tool.dig("inputSchema", "required"), name
          assert_equal 0, tool.dig("inputSchema", "properties", "index", "minimum"), name
        end
      end

      def test_read_only_tools_config_leaves_mutating_tools_unregistered
        reset_resque!
        seed_failure
        with_tools(:read_only) do
          post_jsonrpc(method: "tools/list")
          assert_equal ["get_failure", "list_failures", "overview", "queue_stats", "worker_stats"],
            response.parsed_body.dig("result", "tools").map { |t| t["name"] }.sort

          post_jsonrpc(method: "tools/call", params: {name: "retry_failure", arguments: {failure_id: failure_id_at(0)}})
          assert_response :ok
          assert_equal "Tool not found: retry_failure", response.parsed_body.dig("error", "data")
        end
        assert_equal 0, Resque.size("default")
        assert_nil Resque::Failure.all(0, 1)["retried_at"]
      end

      def test_clear_failure_tool_call_round_trips
        reset_resque!
        seed_failure(args: [0])
        seed_failure(queue: "imports", klass: "ImportWorker", args: [812])
        id = failure_id_at(1)

        post_jsonrpc(method: "tools/call", params: {name: "clear_failure", arguments: {failure_id: id, index: 1}})

        assert_response :ok
        result = response.parsed_body.fetch("result")
        refute result["isError"], result.dig("content", 0, "text")
        content = result.fetch("structuredContent")
        assert_equal id, content.dig("removed", "failure_id")
        assert_equal "ImportWorker", content.dig("removed", "class")
        assert_equal 1, content["remaining_failures"]
        assert_includes content["note"], "moved down by one index"
        assert_equal 1, Resque::Failure.count

        post_jsonrpc(method: "tools/call", params: {name: "clear_failure", arguments: {failure_id: id}}, id: 2)
        result = response.parsed_body.fetch("result")
        assert result["isError"]
        assert_includes result.dig("content", 0, "text"), "No failure with failure_id"
        assert_equal 1, Resque::Failure.count
      end

      def test_worker_stats_tool_call_round_trips
        reset_resque!
        worker = seed_worker("imports", hostname: "host-a", pid: 4021)
        start_working(worker, queue: "imports", klass: "ImportWorker", args: [812])

        post_jsonrpc(method: "tools/call", params: {name: "worker_stats", arguments: {}})

        assert_response :ok
        result = response.parsed_body.fetch("result")
        refute result["isError"]
        content = result.fetch("structuredContent")
        assert_equal 1, content.dig("counts", "working")
        record = content["workers"].first
        assert_equal "host-a:4021:imports", record["id"]
        assert_equal "[812]", record.dig("current_job", "args_preview")
      end

      def test_failure_tools_round_trip
        reset_resque!
        seed_failure(queue: "imports", klass: "ImportWorker", args: [812], message: "boom")

        post_jsonrpc(method: "tools/call", params: {
          name: "list_failures", arguments: {}
        })
        assert_response :ok
        result = response.parsed_body.fetch("result")
        refute result["isError"]
        failure = result.dig("structuredContent", "failures").first
        assert_equal 0, failure["index"]
        assert_equal "ImportWorker", failure["class"]
        refute failure.key?("backtrace")

        post_jsonrpc(method: "tools/call", params: {
          name: "get_failure", arguments: {index: 0}
        }, id: 2)
        assert_response :ok
        result = response.parsed_body.fetch("result")
        refute result["isError"]
        content = result.fetch("structuredContent")
        assert_equal [812], content["args"]
        assert_kind_of Array, content["backtrace"]
      end

      def test_get_failure_backtrace_limit_round_trips
        reset_resque!
        seed_failure

        post_jsonrpc(method: "tools/call", params: {
          name: "get_failure", arguments: {index: 0, backtrace_limit: 1}
        })

        assert_response :ok
        result = response.parsed_body.fetch("result")
        refute result["isError"]
        content = result.fetch("structuredContent")
        assert_equal 1, content["backtrace"].size
        assert_operator content["backtrace_omitted"], :>, 0
      end

      def test_get_failure_large_backtrace_limit_is_served_not_rejected
        reset_resque!
        seed_failure

        post_jsonrpc(method: "tools/call", params: {
          name: "get_failure", arguments: {index: 0, backtrace_limit: 1000}
        })

        assert_response :ok
        result = response.parsed_body.fetch("result")
        refute result["isError"], result.dig("content", 0, "text")
        assert_equal 0, result.fetch("structuredContent")["backtrace_omitted"]
      end

      def test_retry_failure_tool_call_round_trips
        reset_resque!
        seed_failure(queue: "imports", klass: "ImportWorker", args: [812])
        id = failure_id_at(0)

        post_jsonrpc(method: "tools/call", params: {
          name: "retry_failure", arguments: {failure_id: id, index: 0}
        })

        assert_response :ok
        result = response.parsed_body.fetch("result")
        refute result["isError"]
        content = result.fetch("structuredContent")
        assert_equal id, content.dig("retried", "failure_id")
        assert_equal "ImportWorker", content.dig("retried", "class")
        assert_equal false, content["record_removed"]
        refute_nil Resque::Failure.all(0, 1)["retried_at"]
        assert_equal({"class" => "ImportWorker", "args" => [812]}, Resque.peek("imports"))
      end

      def test_retry_failure_errors_are_tool_errors_over_http
        reset_resque!
        seed_failure

        post_jsonrpc(method: "tools/call", params: {name: "retry_failure", arguments: {failure_id: "nope"}})
        assert_response :ok
        result = response.parsed_body.fetch("result")
        assert result["isError"]
        assert_includes result.dig("content", 0, "text"), "No failure with failure_id"

        post_jsonrpc(method: "tools/call", params: {name: "retry_failure", arguments: {index: 0}}, id: 2)
        assert_response :ok
        result = response.parsed_body.fetch("result")
        assert result["isError"]
        assert_includes result.dig("content", 0, "text"), "failure_id"
        assert_equal 0, Resque.size("default")
        assert_nil Resque::Failure.all(0, 1)["retried_at"]
      end

      def test_queue_stats_tool_call_round_trips
        reset_resque!
        seed_jobs("imports", "ImportWorker", count: 2, args: [812])

        post_jsonrpc(method: "tools/call", params: {
          name: "queue_stats",
          arguments: {queue: "imports", include_jobs: true, limit: 1}
        })

        assert_response :ok
        result = response.parsed_body.fetch("result")
        refute result["isError"]
        content = result.fetch("structuredContent")
        assert_equal 2, content["size"]
        assert_equal [{"class" => "ImportWorker", "args_preview" => "[812]"}], content["jobs"]
        assert_equal 1, content.dig("page", "next_offset")
      end

      def test_overview_tool_call_round_trips
        reset_resque!
        seed_jobs("imports", "ImportWorker", count: 2)

        post_jsonrpc(method: "tools/call", params: {name: "overview", arguments: {}})

        assert_response :ok
        result = response.parsed_body.fetch("result")
        refute result["isError"]
        content = result.fetch("structuredContent")
        assert_equal 2, content["pending"]
        assert_equal({"imports" => 2}, content["queue_sizes"])
        assert_equal "test", content.dig("meta", "environment")
      end

      def test_args_are_filtered_via_rails_filter_parameters_by_default
        reset_resque!
        seed_failure(args: [{"password" => "hunter2", "batch" => 7}])

        post_jsonrpc(method: "tools/call", params: {name: "get_failure", arguments: {index: 0}})

        assert_response :ok
        refute_includes response.body, "hunter2"
        args = response.parsed_body.dig("result", "structuredContent", "args")
        assert_equal "[FILTERED]", args.first["password"]
        assert_equal 7, args.first["batch"]
      end

      def test_explicit_gem_config_replaces_the_rails_filter_list
        reset_resque!
        seed_failure(args: [{"password" => "hunter2"}])

        with_filter_parameters([]) do
          post_jsonrpc(method: "tools/call", params: {name: "get_failure", arguments: {index: 0}})
        end

        args = response.parsed_body.dig("result", "structuredContent", "args")
        assert_equal "hunter2", args.first["password"],
          "explicit filter_parameters must replace, not merge with, the Rails list"
      end

      def test_modern_lifecycle_tool_call_round_trips
        skip "mcp < 1.2 has no SEP-2575 lifecycle" unless modern_lifecycle_supported?
        reset_resque!
        Resque.enqueue_to("imports", Class.new { def self.name = "ImportWorker" })

        post_modern_jsonrpc(method: "tools/call", params: {name: "overview", arguments: {}})

        assert_response :ok
        result = response.parsed_body.fetch("result")
        refute result["isError"]
        assert result.fetch("structuredContent").key?("pending")
      end

      def test_modern_lifecycle_subscriptions_listen_is_refused_not_crashed
        skip "mcp < 1.2 has no SEP-2575 lifecycle" unless modern_lifecycle_supported?
        post_modern_jsonrpc(method: "subscriptions/listen", params: {notifications: {}})

        assert_response :ok
        assert_equal 1, response.parsed_body.fetch("id"), "the client must be able to correlate the refusal"
        error = response.parsed_body.fetch("error")
        assert_equal(-32601, error.fetch("code"))
        assert_includes error.fetch("message"), "subscriptions/listen"
      end

      # An over-trimmed capabilities hash turns these into -32603s.
      def test_empty_prompt_and_resource_lists_are_served_not_internal_errors
        {"resources/list" => "resources", "prompts/list" => "prompts"}.each do |method, key|
          post_jsonrpc(method: method)

          assert_response :ok
          body = response.parsed_body
          refute body.key?("error"), "#{method} answered with #{body["error"].inspect}"
          assert_equal [], body.dig("result", key)
        end
      end

      def test_discover_advertises_only_capabilities_the_endpoint_serves
        skip "mcp < 1.2 has no SEP-2575 lifecycle" unless modern_lifecycle_supported?
        post_modern_jsonrpc(method: "server/discover")

        assert_response :ok
        capabilities = response.parsed_body.fetch("result").fetch("capabilities")
        assert capabilities.key?("tools")
        capabilities.each_value do |flags|
          refute flags.key?("listChanged"), "listChanged promises a stream this endpoint declines"
          refute flags.key?("subscribe"), "subscribe promises a stream this endpoint declines"
        end
      end

      def test_non_post_verbs_are_method_not_allowed
        %i[get delete put patch options].each do |verb|
          public_send(verb, McpRequestHelpers::ENDPOINT)
          assert_response :method_not_allowed, "#{verb.upcase} should be 405"
        end
      end
    end
  end
end
