module Prosopite
  # Active Record can spell out table.* column by column. A migration then changes
  # the SELECT, even in a query whose N+1 is already in the todo file.
  class TodoQuery
    IDENTIFIER = /(?:"(?:[^"]|"")++"|`(?:[^`]|``)++`)/
    SELECT = %r{\A\s*(?:/\*.*?\*/\s*)*+(?:SELECT|WITH)\s}im
    # Backslashes escape quotes in MySQL and in PostgreSQL's E'...' strings.
    ESCAPED_STRING = /'(?:\\.|''|[^'\\])*'/m
    TOKEN = %r{
      #{IDENTIFIER} | \bE#{ESCAPED_STRING} | '(?:''|[^'])*' | (?-i:(\$(?:[a-zA-Z_]\w*)?\$).*?\1)
      | /\*.*?\*/ | --[^\n]* | \bIS\s+(?:NOT\s+)?DISTINCT\s+FROM\b
      | \bSELECT\s+(?:/\*.*?\*/\s*)*+(?:DISTINCT\s+)?
      | [()] | ,\s* | (?<!\s)\s+FROM\s
    }imx
    MYSQL_TOKEN = Regexp.union(ESCAPED_STRING, TOKEN)
    FIELD = /\A((?:#{IDENTIFIER}\.)+)(#{IDENTIFIER})(?:\s+AS\s+(t\d+)_r(\d+))?\z/i

    # Only commas and FROM at the top level separate columns. A custom select
    # can contain e.g. COALESCE(a, b), a quoted string or a subquery.
    def self.fields(query, db_adapter)
      fields = []
      start = nil
      depth = 0
      query.scan(db_adapter.to_s.match?(/mysql|trilogy/i) ? MYSQL_TOKEN : TOKEN) do
        match = Regexp.last_match
        token = match[0]
        case token
        when '(' then depth += 1
        when ')' then depth -= 1
        when /\ASELECT/i
          # Skip the queries inside WITH clauses.
          start = match.end(0) if depth.zero?
        when /\A[,\s]/
          next unless start && depth.zero?

          fields << [start, FIELD.match(query[start...match.begin(0)])]
          return [fields, match.begin(0)] unless token.start_with?(',')

          start = match.end(0)
        end
      end
      nil
    end

    def self.parse(query, db_adapter)
      return unless SELECT.match?(query.to_s)

      items, finish = fields(query, db_adapter)
      return unless items

      # eager_load appends its own columns after the expressions of the app.
      eager = items.index { |_, field| field && field[3] == 't0' && field[4] == '0' }
      items = items.drop(eager) if eager
      columns = {}
      items.each do |_, field|
        return unless field && field[3].nil? == eager.nil?

        names = columns[[field[1], field[3]]] ||= []
        return if eager && field[4].to_i != names.size

        names << field[2]
      end

      new(query, items.first.first...finish, columns, db_adapter)
    end

    attr_reader :columns, :list

    def initialize(query, range, columns, db_adapter)
      @query, @range, @columns, @db_adapter = query, range, columns, db_adapter
      @list = query[range]
    end

    # Try the fingerprint of today's query with just the added columns
    # removed. The rest, including joins, conditions and expressions, still
    # has to match the fingerprint recorded in the file.
    def with_recorded_columns(entry)
      recorded = TodoQuery.parse(entry['query'], @db_adapter)
      return unless recorded && recorded.columns.keys == columns.keys
      return unless recorded.columns.values.sum(&:size) < columns.values.sum(&:size)

      columns.each do |key, names|
        previous = recorded.columns[key]
        # Older files don't distinguish explicit selects from column lists.
        # For those, only accept appended columns or Rails' eager load aliases.
        return unless key.last || entry['enumerated'] || names.take(previous.size) == previous
        return unless names.uniq == names && (names & previous) == previous
      end

      @query.dup.tap { |sql| sql[@range] = recorded.list }
    end

    # A longer explicit select or pluck may be a new N+1. For plain lists,
    # check the model's full set of columns without loading any schemas.
    def enumerated?
      table, eager = columns.keys.first
      return true if eager
      return false unless columns.size == 1

      name = table.scan(IDENTIFIER).map { |part| unquote(part) }.join('.')
      names = columns.values.first.map { |column| unquote(column) }
      ActiveRecord::Base.descendants.any? do |model|
        model.send(:schema_loaded?) && model.table_name == name &&
          (model.try(:enumerate_columns_in_select_statements) || model.ignored_columns.any?) &&
          model.column_names == names
      rescue StandardError
        # A model can depend on e.g. a tenant that's no longer set at finish.
        false
      end
    end

    private

    def unquote(identifier)
      quote = identifier[0]
      identifier[1...-1].gsub(quote * 2, quote)
    end
  end
  private_constant :TodoQuery
end
