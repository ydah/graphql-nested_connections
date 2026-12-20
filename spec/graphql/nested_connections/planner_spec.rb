# frozen_string_literal: true

RSpec.describe GraphQL::NestedConnections::Planner do
  def page_size(first, schema_max: nil, **field_options)
    schema = schema_with(max_page_size: schema_max, **field_options)
    field = schema.query.fields["posts"].type.unwrap.fields["comments"]
    described_class.page_size(field, first, schema)
  end

  it "takes first, capped by max_page_size" do
    expect(page_size(3, max_page_size: 5)).to eq(3)
    expect(page_size(9, max_page_size: 5)).to eq(5)
  end

  it "falls back to default_page_size, then max_page_size, when first is omitted" do
    expect(page_size(nil, max_page_size: 5, default_page_size: 2)).to eq(2)
    expect(page_size(nil, max_page_size: 5)).to eq(5)
    expect(page_size(nil, default_page_size: 4)).to eq(4)
  end

  it "caps default_page_size by max_page_size" do
    expect(page_size(nil, max_page_size: 3, default_page_size: 9)).to eq(3)
  end

  it "reads the schema's page sizes when the field has none" do
    expect(page_size(nil, schema_max: 7)).to eq(7)
    expect(page_size(20, schema_max: 7)).to eq(7)
  end

  it "refuses to load without any page size" do
    expect { page_size(3) }.to raise_error(GraphQL::NestedConnections::ConfigurationError, /set max_page_size/)
  end

  it "keeps 0 and treats a negative first as 0" do
    expect(page_size(0, max_page_size: 5)).to eq(0)
    expect(page_size(-4, max_page_size: 5)).to eq(0)
  end

  describe ".plan" do
    before { Post.create!(title: "a") }

    def plan(query)
      captured = nil
      schema = schema_with
      post_type = schema.query.fields["posts"].type.unwrap
      post_type.define_singleton_method(:__nc_comments) do |objects, context, lookahead:, **|
        captured = GraphQL::NestedConnections::Planner.plan(lookahead, context)
        objects.map { nil }
      end
      result = schema.execute_next(query).to_h
      [captured, result]
    end

    it "reads first and after through the lookahead and notes whether totalCount is selected" do
      captured, = plan('{ posts { comments(first: 2, after: "abc") { totalCount } } }')
      expect(captured).to eq(described_class::Plan.new(first: 2, after: "abc", total_count: true))
      captured, = plan("{ posts { comments(first: 2) { edges { cursor } } } }")
      expect(captured.total_count).to be(false)
    end

    it "rejects last and before" do
      _, result = plan("{ posts { comments(last: 2) { edges { cursor } } } }")
      expect(result["errors"].map { |e| e["message"] }).to eq(["last/before are not supported yet"])
      _, result = plan('{ posts { comments(before: "x") { edges { cursor } } } }')
      expect(result["errors"].map { |e| e["message"] }).to eq(["last/before are not supported yet"])
    end
  end
end
