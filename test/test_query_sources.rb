require 'test_helper'

class TestQuerySources < Minitest::Test
  NUMBERS = ->(query) { query.gsub(/\d+/, '?') }

  def setup
    # Other tests leave it on
    Prosopite.raise = false
    Prosopite.register_adapter('Cache', fingerprint: NUMBERS)
    Prosopite.register_adapter('Search', fingerprint: NUMBERS)
  end

  def teardown
    Prosopite.instance_variable_get(:@adapters).clear
  end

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
  end

  def test_the_fingerprint_of_an_adapter_is_only_for_its_queries
    Prosopite.register_adapter('Cache', fingerprint: ->(_query) { 'cache' })
    Prosopite.register_adapter('Search', fingerprint: ->(_query) { 'search' })
    create_list(:chair, 2).each { |c| create(:leg, chair: c) }

    n_plus_ones = Prosopite.n_plus_one_queries do
      %w[Cache Search].each { |adapter| 2.times { |i| Prosopite.record_query("GET user:#{i}", adapter: adapter) } }
      Chair.last(2).each { |c| c.legs.first }
    end

    assert_equal ['cache', 'search', 'select "legs".* from "legs" where "legs"."chair_id" = ? order by "legs"."id" limit ?'],
                 n_plus_ones.map { |n| n[:fingerprint] }
  end

  def test_adapter_with_the_name_of_a_database_adapter
    name = ActiveRecord::Base.connection.adapter_name
    Prosopite.register_adapter(name, fingerprint: ->(_query) { 'other' }, fixes: ->(_queries) { ['other'] })
    create_list(:chair, 2).each { |c| create(:leg, chair: c) }

    n_plus_ones = Prosopite.n_plus_one_queries do
      chairs = Chair.last(2)
      chairs.each { |c| c.legs.first }
      2.times { Prosopite.record_query('GET user:1', adapter: name) }
    end

    # SQL queries keep their fingerprint and fixes
    assert_match(/\Aselect "legs"/, n_plus_ones.first[:fingerprint])
    assert_match(/\AChair\.includes\(:legs\)/, n_plus_ones.first[:fixes].first)
    refute n_plus_ones.first.key?(:adapter)
    assert_equal [['other', ['other'], name]], n_plus_ones.drop(1).map { |n| n.values_at(:fingerprint, :fixes, :adapter) }
  end

  def test_fingerprint_of_an_extension_for_sql_is_not_for_recorded_queries
    fingerprint = Prosopite.singleton_class.instance_method(:fingerprint)
    Prosopite.singleton_class.define_method(:fingerprint) { |_query| raise 'only for SQL' }

    n_plus_ones = Prosopite.n_plus_one_queries do
      2.times { |i| Prosopite.record_query("GET user:#{i}", adapter: 'Cache') }
    end

    assert_equal ['GET user:?'], n_plus_ones.map { |n| n[:fingerprint] }
  ensure
    Prosopite.singleton_class.define_method(:fingerprint, fingerprint)
  end

  def test_fingerprint_that_is_not_a_string
    Prosopite.register_adapter('Cache', fingerprint: ->(_query) { :get })

    n_plus_ones = Prosopite.n_plus_one_queries do
      2.times { |i| Prosopite.record_query("GET user:#{i}", adapter: 'Cache') }
    end

    assert_equal ['get'], n_plus_ones.map { |n| n[:fingerprint] }
  end

  def test_queries_without_a_fingerprint_are_of_no_n_plus_one
    Prosopite.register_adapter('Cache', fingerprint: ->(query) { query[/\AGET \w+/] })

    n_plus_ones = Prosopite.n_plus_one_queries do
      ['GET user:1', 'SET user:1', 'DEL user:2', 'GET user:2', 'INCR user:3'].each do |query|
        Prosopite.record_query(query, adapter: 'Cache')
      end
    end

    assert_equal [['GET user:1', 'GET user:2']], n_plus_ones.map { |n| n[:queries] }
  end

  def test_fingerprint_that_fails_raises_its_error
    Prosopite.register_adapter('Cache', fingerprint: ->(_query) { raise KeyError, 'boom' })

    error = assert_raises(KeyError) do
      Prosopite.n_plus_one_queries do
        2.times { |i| Prosopite.record_query("GET user:#{i}", adapter: 'Cache') }
      end
    end

    assert_equal 'boom', error.message
  end

  def test_registering_an_adapter_again_replaces_it
    Prosopite.register_adapter('Cache', fingerprint: ->(_query) { 'first' })
    assert_nil Prosopite.register_adapter('Cache', fingerprint: ->(_query) { 'second' })

    n_plus_ones = Prosopite.n_plus_one_queries do
      2.times { |i| Prosopite.record_query("GET user:#{i}", adapter: 'Cache') }
    end

    assert_equal ['second'], n_plus_ones.map { |n| n[:fingerprint] }
  end

  def test_adapters_of_the_wrong_type
    assert_raises(ArgumentError) { Prosopite.register_adapter(:memory, fingerprint: NUMBERS) }
    assert_raises(ArgumentError) { Prosopite.register_adapter('Memory', fingerprint: nil) }
    assert_raises(ArgumentError) { Prosopite.register_adapter('Memory', fingerprint: NUMBERS, fixes: 'MGET') }

    refute Prosopite.instance_variable_get(:@adapters).key?('Memory')
  end

  # Outside a scan too, so that the errors don't depend on what is scanned
  def test_queries_that_can_not_be_recorded
    assert_raises(ArgumentError) { Prosopite.record_query({ get: 1 }, adapter: 'Cache') }
    assert_raises(ArgumentError) { Prosopite.record_query('GET user:1', adapter: :Cache) }
    [nil, '1.5', Time.now, 2.seconds].each do |duration|
      assert_raises(ArgumentError) { Prosopite.record_query('GET user:1', adapter: 'Cache', duration_ms: duration) }
    end

    error = assert_raises(ArgumentError) { Prosopite.record_query('GET user:1', adapter: 'Memory') }
    assert_match(/Prosopite\.register_adapter/, error.message)
  end

  def test_only_queries_of_the_call_stack_of_the_caller
    assert_raises(ArgumentError) { Prosopite.record_query('GET user:1', adapter: 'Cache', location_key: 'user') }
    assert_raises(ArgumentError) { Prosopite.record_query('GET user:1', adapter: 'Cache', call_stack: caller_locations) }
    refute_respond_to Prosopite, :scan_data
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
  end

  def test_fixes_that_are_not_an_array_of_strings
    { 'MGET' => ['MGET'], nil => [], [:mget, nil, 1] => %w[mget 1], ["MGET \xFF".b] => ["MGET \uFFFD"] }.each do |returned, fixes|
      Prosopite.register_adapter('Cache', fingerprint: ->(query) { query }, fixes: ->(_queries) { returned })

      notification = Prosopite.n_plus_one_queries do
        2.times { Prosopite.record_query('GET user:1', adapter: 'Cache') }
      end.first

      assert_equal fixes, notification[:fixes]
      assert Prosopite.notification_message(notification)
    end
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
  end

  def test_no_fixes_without_the_ones_of_a_registered_adapter
    # A query that an association of the models runs too
    n_plus_ones = Prosopite.n_plus_one_queries do
      2.times { Prosopite.record_query('SELECT "legs".* FROM "legs" WHERE "legs"."chair_id" = 1', adapter: 'Search') }
    end

    assert_equal [[]], n_plus_ones.map { |n| n[:fixes] }
  end

  def test_queries_of_other_sources_are_not_where_records_are_loaded
    Prosopite.backtrace_cleaner = ActiveSupport::BacktraceCleaner.new
    create_list(:chair, 2).each { |c| create(:leg, chair: c) }

    notification = Prosopite.n_plus_one_queries do
      chairs = Chair.last(2); @line = __LINE__
      Prosopite.record_query('SELECT * FROM chairs', adapter: 'Search')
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
    n_plus_one = ->(adapter) { scan { 2.times { |i| Prosopite.record_query("GET user:#{i}", adapter: adapter) } } }

    assert_equal [], n_plus_one.call('Cache')
    assert_equal [], n_plus_one.call('Cache')
    Prosopite.record_todo = false

    entries = YAML.safe_load(File.read(todo_file))
    assert_equal [['GET user:?', 'GET user:0', 'Cache']], entries.map { |e| e.values_at('fingerprint', 'query', 'adapter') }
    assert entries.first['location'].end_with?('test/test_query_sources.rb')
    assert_equal [], n_plus_one.call('Cache')
    # Not the same queries of another adapter from the same file
    assert_equal ['Search'], n_plus_one.call('Search').map { |n| n[:adapter] }

    # Nor with an entry without an adapter, like the ones of SQL queries
    File.write(todo_file, [entries.first.except('adapter')].to_yaml)
    Prosopite.todo_file = todo_file
    assert_equal ['Cache'], n_plus_one.call('Cache').map { |n| n[:adapter] }
  ensure
    Prosopite.todo_file = nil
    Prosopite.record_todo = nil
    Prosopite.backtrace_cleaner = nil
    FileUtils.rm_f(todo_file)
  end

  def test_todo_entries_of_adapters_with_the_same_queries
    todo_file = File.expand_path('../tmp/prosopite_sources_todo.yml', __dir__)
    FileUtils.mkdir_p(File.dirname(todo_file))
    FileUtils.rm_f(todo_file)
    Prosopite.todo_file = todo_file
    Prosopite.record_todo = true

    scan do
      %w[Search Cache].each { |adapter| 2.times { Prosopite.record_query('GET user:1', adapter: adapter) } }
    end

    # Both, in the same order whichever is recorded first
    assert_equal %w[Cache Search], YAML.safe_load(File.read(todo_file)).map { |e| e['adapter'] }

    Prosopite.record_todo = false
    assert_equal [], scan { 2.times { Prosopite.record_query('GET user:2', adapter: 'Cache') } }
    assert_equal 1, scan { 2.times { Prosopite.record_query('GET product:2', adapter: 'Cache') } }.size
  ensure
    Prosopite.todo_file = nil
    Prosopite.record_todo = nil
    FileUtils.rm_f(todo_file)
  end

  def test_todo_entries_of_sql_queries_have_no_adapter
    todo_file = File.expand_path('../tmp/prosopite_sources_todo.yml', __dir__)
    FileUtils.mkdir_p(File.dirname(todo_file))
    FileUtils.rm_f(todo_file)
    Prosopite.todo_file = todo_file
    Prosopite.record_todo = true
    create_list(:chair, 2).each { |c| create(:leg, chair: c) }

    scan { Chair.last(2).each { |c| c.legs.first } }

    assert_equal [%w[fingerprint location query]], YAML.safe_load(File.read(todo_file)).map(&:keys)
  ensure
    Prosopite.todo_file = nil
    Prosopite.record_todo = nil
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
    Prosopite.backtrace_cleaner = ActiveSupport::BacktraceCleaner.new
    Prosopite.min_n_queries = 1

    n_plus_ones = Prosopite.n_plus_one_queries { Prosopite.record_query('GET user:1', adapter: 'Cache') }

    # Their call stacks aren't kept
    assert_equal [[]], n_plus_ones.map { |n| n[:call_stack] }
  ensure
    Prosopite.min_n_queries = 2
    Prosopite.backtrace_cleaner = nil
  end

  def test_fixes_of_a_registered_adapter_that_fail
    Prosopite.register_adapter('Cache', fingerprint: ->(query) { query }, fixes: ->(_queries) { raise 'boom' })

    n_plus_ones = Prosopite.n_plus_one_queries do
      2.times { Prosopite.record_query('GET user:1', adapter: 'Cache') }
    end

    assert_equal 1, n_plus_ones.size
    assert_empty n_plus_ones.first[:fixes]
  end

  def test_where_records_are_loaded_after_many_single_queries
    Prosopite.backtrace_cleaner = ActiveSupport::BacktraceCleaner.new
    create_list(:chair, 2).each { |c| create(:leg, chair: c) }

    notification = Prosopite.n_plus_one_queries do
      # Single queries of as many locations as the call stacks that are kept
      Prosopite::MAX_SINGLE_CALLERS.times do |i|
        Prosopite.register_adapter("Cache #{i}", fingerprint: NUMBERS)
        Prosopite.record_query("GET user:#{i}", adapter: "Cache #{i}")
      end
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

  def test_durations
    n_plus_ones = Prosopite.n_plus_one_queries do
      [1.5, 2].each { |duration| Prosopite.record_query('GET user:1', adapter: 'Cache', duration_ms: duration) }
    end

    assert_equal [3.5], n_plus_ones.map { |n| n[:duration_ms] }
  end

  def test_message_shows_the_adapter
    notification = Prosopite.n_plus_one_queries do
      2.times { Prosopite.record_query('GET user:1', adapter: 'Cache', duration_ms: 1) }
    end.first

    assert Prosopite.notification_message(notification).start_with?("N+1 queries detected (Cache, 2.0ms):\n  GET user:1\n")

    Prosopite.display_query_count = true
    assert Prosopite.notification_message(notification).start_with?('N+1 queries detected (Cache, 2 queries, 2.0ms):')
  ensure
    Prosopite.display_query_count = nil
  end

  # Fingerprints, messages and reports need text
  def test_queries_that_are_not_valid_text
    json_report = File.expand_path('../tmp/prosopite_sources_report.jsonl', __dir__)
    FileUtils.mkdir_p(File.dirname(json_report))
    FileUtils.rm_f(json_report)
    Prosopite.json_report = json_report
    Prosopite.ignore_queries = [/ignored/]

    notifications = scan do
      2.times { |i| Prosopite.record_query("GET \xFF:#{i}", adapter: 'Cache') }
      2.times { |i| Prosopite.record_query("GET \xFF:#{i}".b, adapter: 'Cache') }
      2.times { |i| Prosopite.record_query("GET \xFC:#{i}".force_encoding(Encoding::ISO_8859_1), adapter: 'Cache') }
      2.times { |i| Prosopite.record_query("GET \xFC:#{i}".force_encoding(Encoding::US_ASCII), adapter: 'Cache') }
      # Binary strings whose bytes are UTF-8, e.g. read from a socket
      2.times { |i| Prosopite.record_query("GET café:#{i}".b, adapter: 'Cache') }
      2.times { |i| Prosopite.record_query("GET user:#{i}".b, adapter: 'Cache') }
    end

    assert_equal [["GET \uFFFD:0", "GET \uFFFD:1"]] * 4 + [['GET café:0', 'GET café:1'], ['GET user:0', 'GET user:1']],
                 notifications.map { |n| n[:queries] }
    assert_equal ["GET \uFFFD:?"] * 4 + ['GET café:?', 'GET user:?'], notifications.map { |n| n[:fingerprint] }
    assert notifications.flat_map { |n| n[:queries] }.all? { |q| q.encoding == Encoding::UTF_8 && q.valid_encoding? }
    assert_equal 6, File.readlines(json_report).size
    assert_includes Prosopite.notification_message(notifications.first.merge(context: 'ü')), "GET \uFFFD:0"
  ensure
    Prosopite.json_report = nil
    Prosopite.ignore_queries = nil
    FileUtils.rm_f(json_report)
  end

  def test_queries_are_plain_copies_of_the_strings_of_the_caller
    todo_file = File.expand_path('../tmp/prosopite_sources_todo.yml', __dir__)
    FileUtils.mkdir_p(File.dirname(todo_file))
    FileUtils.rm_f(todo_file)
    Prosopite.todo_file = todo_file
    Prosopite.record_todo = true
    query = Class.new(String).new('GET user:1')

    notification = Prosopite.n_plus_one_queries do
      2.times { Prosopite.record_query(query, adapter: 'Cache') }
      query << "\xFF"
    end.first
    scan { 2.times { Prosopite.record_query(query, adapter: 'Cache') } }

    assert_equal ['GET user:1', 'GET user:1'], notification[:queries]
    assert notification[:queries].all? { |q| q.instance_of?(String) }
    # Not a class that the file can't be loaded with
    assert_equal ["GET user:1\uFFFD"], YAML.safe_load(File.read(todo_file)).map { |e| e['query'] }
  ensure
    Prosopite.todo_file = nil
    Prosopite.record_todo = nil
    FileUtils.rm_f(todo_file)
  end

  def test_strings_of_the_caller_are_left_as_they_are
    changed = +'GET user:1'
    binary = "GET \xFF:1".b

    n_plus_ones = Prosopite.n_plus_one_queries do
      2.times { Prosopite.record_query(changed, adapter: 'Cache') }
      2.times { Prosopite.record_query(binary, adapter: 'Cache') }
      2.times { Prosopite.record_query('GET user:2'.freeze, adapter: 'Cache') }
      changed << ' later'
    end

    assert_equal [['GET user:1'] * 2, ["GET \uFFFD:1"] * 2, ['GET user:2'] * 2], n_plus_ones.map { |n| n[:queries] }
    assert_equal [Encoding::BINARY, "GET \xFF:1".b], [binary.encoding, binary]
  end

  def test_fingerprint_that_fails_ends_the_scan
    Prosopite.register_adapter('Cache', fingerprint: ->(_query) { raise KeyError, 'boom' })

    assert_raises(KeyError) { scan { 2.times { Prosopite.record_query('GET user:1', adapter: 'Cache') } } }

    refute Prosopite.scan?
    assert_equal false, Prosopite.record_query('GET user:1', adapter: 'Cache')
  end

  def test_queries_in_other_threads_are_not_of_the_scan
    recorded = nil

    n_plus_ones = Prosopite.n_plus_one_queries do
      2.times { recorded = Thread.new { Prosopite.record_query('GET user:1', adapter: 'Cache') }.value }
    end

    assert_equal false, recorded
    assert_empty n_plus_ones
  end

  def test_ignore_location_paths
    Prosopite.ignore_location_paths = [/sources_helper/]
    # The same call stack but for the frames of a file to ignore
    record = ->(line) { eval("Prosopite.record_query('GET user:1', adapter: 'Cache')", binding, 'sources_helper.rb', line) }

    n_plus_ones = Prosopite.n_plus_one_queries { [1, 2].each { |line| record.call(line) } }

    assert_equal 1, n_plus_ones.size
  ensure
    Prosopite.ignore_location_paths = nil
  end

  def test_github_annotations_of_adapters_with_the_same_queries
    Prosopite.github_annotations = true

    out, = capture_io do
      scan do
        %w[Cache Search].each { |adapter| 2.times { Prosopite.record_query('GET user:1', adapter: adapter) } }
      end
    end

    assert_equal 2, out.lines.grep(/\A::warning /).size
  ensure
    Prosopite.github_annotations = nil
    Prosopite.instance_variable_set(:@github_annotated, nil)
  end

  def test_queries_in_a_fiber_of_the_scan
    skip 'Fiber storage needs Ruby 3.2+' unless Prosopite::FIBER_STORAGE

    n_plus_ones = Prosopite.n_plus_one_queries do
      2.times { |i| Fiber.new { Prosopite.record_query("GET user:#{i}", adapter: 'Cache') }.resume }
    end

    assert_equal 1, n_plus_ones.size
  end

  private

  def scan(&block)
    Prosopite.scan
    block.call
    Prosopite.finish
  end
end
