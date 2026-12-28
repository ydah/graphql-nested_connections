# frozen_string_literal: true

RSpec.describe "max_count:" do
  before { [1, 2, 3, 5].each { |size| create_post(size) } }

  def counts(schema, selection = "{ totalCount }")
    results = %i[execute execute_next].map do |execute|
      schema.public_send(execute, "{ posts { comments#{selection} } }").to_h["data"]["posts"]
    end
    expect(results.first).to eq(results.last)
    results.last.map { |post| post["comments"]["totalCount"] }
  end

  def count_sql(schema)
    sql = []
    ActiveSupport::Notifications.subscribed(->(*, event) { sql << event[:sql] }, "sql.active_record") { counts(schema) }
    sql.grep(/COUNT/)
  end

  STRATEGIES.each do |strategy|
    it "counts no further with #{strategy}, in one query for each max_parents_per_query parents" do
      schema = schema_with(strategy: strategy, max_count: 3, max_parents_per_query: 3)
      expect(counts(schema)).to eq([1, 2, 3, 3])
      sql = count_sql(schema)
      expect(sql.size).to eq(4) # two on each runtime
      expect(sql.grep(/LIMIT 3/).size).to eq(strategy == :window ? 0 : 4)
      expect(sql.grep(/LATERAL/).size).to eq(strategy == :lateral ? 4 : 0)
    end
  end

  it "applies to a page with all children and to a counter cache as well" do
    expect(counts(schema_with(max_count: 3), "{ totalCount nodes { body } }")).to eq([1, 2, 3, 3])
    Post.update_all(counted_comments_count: 70)
    expect(counts(schema_with(association: :counted_comments, counter_cache: true, max_count: 3))).to eq([3] * 4)
  end

  it "counts what filter: leaves, also when that is a join, or distinct, or has preloads" do
    Comment.where(body: "post-c0").update_all(spam: true)
    [->(comments, _context) { comments.where(spam: false) },
     ->(comments, _context) { comments.joins(:post).where(spam: false).includes(:post) },
     ->(comments, _context) { comments.joins(:post).where(spam: false).distinct },
     ->(comments, _context) { comments.eager_load(:post).where(spam: false).order(:body) }].each do |filter|
      expect(counts(schema_with(max_count: 3, filter: filter))).to eq([0, 1, 2, 3])
    end
  end
end
