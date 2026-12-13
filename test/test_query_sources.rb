require 'test_helper'

class TestQuerySources < Minitest::Test
  def test_queries_from_the_same_call_stack
    Prosopite.backtrace_cleaner = ActiveSupport::BacktraceCleaner.new

    n_plus_ones = Prosopite.n_plus_one_queries do
      3.times { |i| Prosopite.record_query("GET user:#{i}", adapter: 'Cache') }
    end

    assert_equal 1, n_plus_ones.size
    assert_equal ['GET user:0', 'GET user:1', 'GET user:2'], n_plus_ones.first[:queries]
    # From the caller of record_query on
    assert_match(/test_query_sources\.rb:#{__LINE__ - 6}:in /, n_plus_ones.first[:call_stack].first)
    assert_equal 'Cache', n_plus_ones.first[:adapter]
  ensure
    Prosopite.backtrace_cleaner = nil
  end

  def test_the_fingerprint_of_a_registered_adapter
    Prosopite.register_adapter('Cache', fingerprint: ->(query) { query.split(':').first })

    n_plus_ones = Prosopite.n_plus_one_queries do
      ['GET user:1', 'GET user:2', 'GET user:abc'].each { |q| Prosopite.record_query(q, adapter: 'Cache') }
    end

    assert_equal ['GET user'], n_plus_ones.map { |n| n[:fingerprint] }
    assert_equal 3, n_plus_ones.first[:queries].size
  ensure
    unregister_adapter('Cache')
  end

  def test_the_fingerprint_of_a_registered_adapter_is_only_for_its_queries
    Prosopite.register_adapter('Cache', fingerprint: ->(_query) { 'cache' })
    create_list(:chair, 2).each { |c| create(:leg, chair: c) }

    n_plus_ones = Prosopite.n_plus_one_queries do
      2.times { |i| Prosopite.record_query("GET user:#{i}", adapter: 'Search') }
      Chair.last(2).each { |c| c.legs.first }
    end

    assert_equal ['get user:?', 'select "legs".* from "legs" where "legs"."chair_id" = ? order by "legs"."id" limit ?'],
                 n_plus_ones.map { |n| n[:fingerprint] }
  ensure
    unregister_adapter('Cache')
  end

  def test_adapter_with_the_name_of_a_database_adapter
    name = ActiveRecord::Base.connection.adapter_name
    Prosopite.register_adapter(name, fingerprint: ->(_query) { 'other' }, fixes: ->(_queries) { ['other'] })
    create_list(:chair, 2).each { |c| create(:leg, chair: c) }

    n_plus_ones = Prosopite.n_plus_one_queries do
      chairs = Chair.last(2)
      chairs.each { |c| c.legs.first }
    end

    # SQL queries keep their fingerprint and fixes
    assert_match(/\Aselect "legs"/, n_plus_ones.first[:fingerprint])
    assert_match(/\AChair\.includes\(:legs\)/, n_plus_ones.first[:fixes].first)
    refute n_plus_ones.first.key?(:adapter)
  ensure
    unregister_adapter(name)
  end

  def test_the_fingerprint_without_a_registered_adapter
    fingerprint = Prosopite.singleton_class.instance_method(:fingerprint)
    # Neither the fingerprint of a database with a name like the adapter's, nor of an extension
    Prosopite.singleton_class.define_method(:fingerprint) { |_query| raise 'only for SQL' }

    n_plus_ones = Prosopite.n_plus_one_queries do
      2.times { |i| Prosopite.record_query("GET /users?id=eq.#{i}&name='a#{i}'", adapter: 'PostgREST') }
    end

    assert_equal ['get /users?id=eq?&name=?'], n_plus_ones.map { |n| n[:fingerprint] }
  ensure
    Prosopite.singleton_class.define_method(:fingerprint, fingerprint)
  end

  def test_fingerprint_that_is_not_a_string
    Prosopite.register_adapter('Cache', fingerprint: ->(_query) { :get })

    n_plus_ones = Prosopite.n_plus_one_queries do
      2.times { |i| Prosopite.record_query("GET user:#{i}", adapter: 'Cache') }
    end

    assert_equal ['get'], n_plus_ones.map { |n| n[:fingerprint] }
  ensure
    unregister_adapter('Cache')
  end

  def test_fingerprint_that_fails_raises_its_error
    Prosopite.register_adapter('Cache', fingerprint: ->(_query) { raise KeyError, 'boom' })

    error = assert_raises(KeyError) do
      Prosopite.n_plus_one_queries do
        2.times { |i| Prosopite.record_query("GET user:#{i}", adapter: 'Cache') }
      end
    end

    assert_equal 'boom', error.message
  ensure
    unregister_adapter('Cache')
  end

  def test_registering_an_adapter_again_replaces_it
    Prosopite.register_adapter('Cache', fingerprint: ->(_query) { 'first' })
    assert_nil Prosopite.register_adapter('Cache', fingerprint: ->(_query) { 'second' })

    n_plus_ones = Prosopite.n_plus_one_queries do
      2.times { |i| Prosopite.record_query("GET user:#{i}", adapter: 'Cache') }
    end

    assert_equal ['second'], n_plus_ones.map { |n| n[:fingerprint] }
  ensure
    unregister_adapter('Cache')
  end

  def test_arguments_of_the_wrong_type
    assert_raises(ArgumentError) { Prosopite.register_adapter(:cache, fingerprint: ->(query) { query }) }
    assert_raises(ArgumentError) { Prosopite.register_adapter('Cache', fingerprint: nil) }
    assert_raises(ArgumentError) { Prosopite.register_adapter('Cache', fingerprint: ->(query) { query }, fixes: 'MGET') }
    refute Prosopite.instance_variable_get(:@adapters).key?('Cache')

    # Outside a scan too, so that they don't depend on what is scanned
    assert_raises(ArgumentError) { Prosopite.record_query({ get: 1 }, adapter: 'Cache') }
    assert_raises(ArgumentError) { Prosopite.record_query('GET user:1', adapter: :cache) }
  end

  def test_the_fixes_of_a_registered_adapter
    Prosopite.register_adapter(
      'Cache',
      fingerprint: ->(query) { query[/\A\w+ \w+/] },
      fixes: ->(queries) { ["MGET #{queries.map { |query| query.split.last }.join(' ')}"] }
    )

    n_plus_ones = Prosopite.n_plus_one_queries do
      2.times { |i| Prosopite.record_query("GET user:#{i}", adapter: 'Cache') }
    end

    assert_equal ['MGET user:0 user:1'], n_plus_ones.first[:fixes]
  ensure
    unregister_adapter('Cache')
  end

  def test_fixes_that_are_not_an_array_of_strings
    { 'MGET' => ['MGET'], nil => [], [:mget, 1] => %w[mget 1] }.each do |returned, fixes|
      Prosopite.register_adapter('Cache', fingerprint: ->(query) { query }, fixes: ->(_queries) { returned })

      notification = Prosopite.n_plus_one_queries do
        2.times { Prosopite.record_query('GET user:1', adapter: 'Cache') }
      end.first

      assert_equal fixes, notification[:fixes]
      assert Prosopite.notification_message(notification)
    end
  ensure
    unregister_adapter('Cache')
  end

  def test_fixes_of_a_registered_adapter_when_fixes_are_off
    Prosopite.suggest_fixes = false
    Prosopite.register_adapter('Cache', fingerprint: ->(query) { query }, fixes: ->(_queries) { ['MGET'] })

    n_plus_ones = Prosopite.n_plus_one_queries do
      2.times { Prosopite.record_query('GET user:1', adapter: 'Cache') }
    end

    assert_empty n_plus_ones.first[:fixes]
  ensure
    Prosopite.suggest_fixes = nil
    unregister_adapter('Cache')
  end

  def test_no_fixes_without_the_ones_of_a_registered_adapter
    Prosopite.register_adapter('Cache', fingerprint: ->(query) { query })

    # A query that an association of the models runs too
    n_plus_ones = Prosopite.n_plus_one_queries do
      2.times { Prosopite.record_query('SELECT "legs".* FROM "legs" WHERE "legs"."chair_id" = 1', adapter: 'Cache') }
      2.times { Prosopite.record_query('SELECT "legs".* FROM "legs" WHERE "legs"."chair_id" = 1', adapter: 'Warehouse') }
    end

    assert_equal [[], []], n_plus_ones.map { |n| n[:fixes] }
  ensure
    unregister_adapter('Cache')
  end

  def test_queries_of_other_sources_are_not_where_records_are_loaded
    Prosopite.backtrace_cleaner = ActiveSupport::BacktraceCleaner.new
    create_list(:chair, 2).each { |c| create(:leg, chair: c) }

    notification = Prosopite.n_plus_one_queries do
      chairs = Chair.last(2); @line = __LINE__
      Prosopite.record_query('SELECT * FROM chairs', adapter: 'Warehouse')
      chairs.each { |c| c.legs.first }
    end.first

    assert_match(/where the chairs are loaded, at .*test_query_sources.rb:#{@line}\z/, notification[:fixes].first)
  ensure
    Prosopite.backtrace_cleaner = nil
  end

  def test_todo_file
    todo_file = File.expand_path('../tmp/prosopite_sources_todo.yml', __dir__)
    FileUtils.mkdir_p(File.dirname(todo_file))
    FileUtils.rm_f(todo_file)
    Prosopite.backtrace_cleaner = ActiveSupport::BacktraceCleaner.new
    Prosopite.todo_file = todo_file
    Prosopite.record_todo = true
    n_plus_one = -> { scan { 2.times { |i| Prosopite.record_query("GET user:#{i}", adapter: 'Cache') } } }

    assert_equal [], n_plus_one.call
    Prosopite.record_todo = false

    entry = YAML.safe_load(File.read(todo_file)).first
    assert_equal ['get user:?', 'GET user:0'], entry.values_at('fingerprint', 'query')
    assert entry['location'].end_with?('test/test_query_sources.rb')
    assert_equal [], n_plus_one.call
  ensure
    Prosopite.todo_file = nil
    Prosopite.record_todo = nil
    Prosopite.backtrace_cleaner = nil
    FileUtils.rm_f(todo_file)
  end

  def test_min_duration_counts_the_durations_given
    Prosopite.min_duration_ms = 5

    assert_equal [], scan { 2.times { Prosopite.record_query('GET user:1', adapter: 'Cache') } }
    assert_equal 1, scan { 2.times { Prosopite.record_query('GET user:1', adapter: 'Cache', duration_ms: 3) } }.size
  ensure
    Prosopite.min_duration_ms = nil
  end

  def test_single_queries_with_min_n_queries_of_one
    Prosopite.min_n_queries = 1

    n_plus_ones = Prosopite.n_plus_one_queries { Prosopite.record_query('GET user:1', adapter: 'Cache') }

    # Their call stacks aren't kept
    assert_equal [[]], n_plus_ones.map { |n| n[:call_stack] }
  ensure
    Prosopite.min_n_queries = 2
  end

  def test_fixes_of_a_registered_adapter_that_fail
    Prosopite.register_adapter('Cache', fingerprint: ->(query) { query }, fixes: ->(_queries) { raise 'boom' })

    n_plus_ones = Prosopite.n_plus_one_queries do
      2.times { Prosopite.record_query('GET user:1', adapter: 'Cache') }
    end

    assert_equal 1, n_plus_ones.size
    assert_empty n_plus_ones.first[:fixes]
  ensure
    unregister_adapter('Cache')
  end

  def test_where_records_are_loaded_after_many_single_queries
    Prosopite.backtrace_cleaner = ActiveSupport::BacktraceCleaner.new
    create_list(:chair, 2).each { |c| create(:leg, chair: c) }

    notification = Prosopite.n_plus_one_queries do
      # Single queries of as many locations as the call stacks that are kept
      Prosopite::MAX_SINGLE_CALLERS.times { |i| Prosopite.record_query("GET user:#{i}", adapter: "Cache #{i}") }
      chairs = Chair.last(2); @line = __LINE__
      chairs.each { |c| c.legs.first }
    end.first

    assert_match(/where the chairs are loaded, at .*test_query_sources.rb:#{@line}\z/, notification[:fixes].first)
  ensure
    Prosopite.backtrace_cleaner = nil
  end

  def test_queries_from_different_call_stacks
    n_plus_ones = Prosopite.n_plus_one_queries do
      Prosopite.record_query('GET user:1', adapter: 'Cache')
      Prosopite.record_query('GET user:2', adapter: 'Cache')
    end

    assert_empty n_plus_ones
  end

  def test_queries_of_different_adapters_from_the_same_call_stack
    n_plus_ones = Prosopite.n_plus_one_queries do
      %w[Cache Search].each { |adapter| Prosopite.record_query('GET user:1', adapter: adapter) }
    end

    assert_empty n_plus_ones
  end

  def test_returns_whether_the_query_was_recorded
    Prosopite.ignore_queries = [/ignored/]

    Prosopite.n_plus_one_queries do
      assert_equal true, Prosopite.record_query('GET user:1', adapter: 'Cache')
      assert_equal false, Prosopite.record_query('GET ignored:1', adapter: 'Cache')
      Prosopite.pause { assert_equal false, Prosopite.record_query('GET user:1', adapter: 'Cache') }
    end
  ensure
    Prosopite.ignore_queries = nil
  end

  def test_no_options_to_count_queries_of_different_call_stacks_together
    Prosopite.n_plus_one_queries do
      assert_raises(ArgumentError) { Prosopite.record_query('GET user:1', adapter: 'Cache', location_key: 'user') }
    end
    refute_respond_to Prosopite, :scan_data
  end

  def test_outside_a_scan
    assert_equal false, Prosopite.record_query('GET user:1', adapter: 'Cache')
  end

  def test_during_a_pause
    n_plus_ones = Prosopite.n_plus_one_queries do
      Prosopite.pause do
        3.times { |i| Prosopite.record_query("GET user:#{i}", adapter: 'Cache') }
      end
    end

    assert_empty n_plus_ones
  end

  def test_ignored_queries
    Prosopite.ignore_queries = [/user/]

    n_plus_ones = Prosopite.n_plus_one_queries do
      3.times { |i| Prosopite.record_query("GET user:#{i}", adapter: 'Cache') }
    end

    assert_empty n_plus_ones
  ensure
    Prosopite.ignore_queries = nil
  end

  def test_the_duration_and_call_stack_of_the_source
    Prosopite.backtrace_cleaner = ActiveSupport::BacktraceCleaner.new
    call_stack = caller_locations

    n_plus_ones = Prosopite.n_plus_one_queries do
      2.times { |i| Prosopite.record_query("GET user:#{i}", adapter: 'Cache', duration_ms: 1.5, call_stack: call_stack) }
    end

    assert_equal 3.0, n_plus_ones.first[:duration_ms]
    refute n_plus_ones.first[:call_stack].any? { |f| f.include?('test_query_sources.rb') }
  ensure
    Prosopite.backtrace_cleaner = nil
  end

  private

  def scan(&block)
    Prosopite.scan
    block.call
    Prosopite.finish
  end

  def unregister_adapter(name)
    Prosopite.instance_variable_get(:@adapters).delete(name)
  end
end
