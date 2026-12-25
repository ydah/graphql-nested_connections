# frozen_string_literal: true

RSpec.describe GraphQL::NestedConnections::CursorCodec do
  let(:codec) { described_class }
  let(:target) { Types::PostType.nested_connection_configs[:comments][nil].target(Post) }
  let(:context) { GraphQL::Query.new(AppSchema, "{ __typename }").context }
  let(:post) { Post.create!(title: "a") }
  let(:comment) { Comment.create!(post: post, body: "x", created_at: Time.utc(2026, 1, 1, 0, 2, 0, 123_456r)) }

  def encode_raw(array) = AppSchema.cursor_encoder.encode(JSON.dump(array), nonce: true)

  it "round-trips the order values to the microsecond" do
    loaded = Comment.find(comment.id)
    cursor = codec.decode(context, codec.encode(context, target, post.id, loaded), target)
    expect(cursor.parent_key).to eq(post.id)
    expect(cursor.values).to eq([loaded.created_at, loaded.id])
    expect(cursor.values.first.usec).to eq(123_456)
  end

  it "uses the schema's cursor_encoder" do
    reversing = Module.new do
      def self.encode(string, nonce: false) = nonce && string.reverse
      def self.decode(string, nonce: false) = nonce && string.reverse
    end
    schema = Class.new(AppSchema) { cursor_encoder(reversing) }
    reversed_context = GraphQL::Query.new(schema, "{ __typename }").context
    cursor = codec.encode(reversed_context, target, post.id, comment)
    expect(JSON.parse(cursor.reverse).first(2)).to eq(["nc1", post.id])
    expect(codec.decode(reversed_context, cursor, target).parent_key).to eq(post.id)
  end

  [
    ["garbage", "not base64"],
    [Base64.urlsafe_encode64("{"), "not JSON"],
    [Base64.urlsafe_encode64("{}"), "not an array"],
    [nil, "a different version"],
    [nil, "the wrong number of values"],
    [nil, "an uncastable value"],
    [nil, "a number too large for its column"],
    [nil, "a string with a NUL character"],
    [nil, "null for a column that is NOT NULL"]
  ].each_with_index do |(cursor, description), index|
    it "rejects a cursor that is #{description}" do
      cursor ||= [
        nil, nil, nil,
        encode_raw(["nc0", 1, "2026-01-01T00:00:00.000000Z", 1]),
        encode_raw(["nc1", 1, 1]),
        encode_raw(["nc1", 1, "not a time", 1]),
        encode_raw(["nc1", 1, "2026-01-01T00:00:00.000000Z", 10**30]),
        encode_raw(["nc1", 1, "2026-01-01T00:00:00.000000Z\0", 1]),
        encode_raw(["nc1", 1, nil, 1])
      ][index]
      expect { codec.decode(context, cursor, target) }.to raise_error(GraphQL::ExecutionError, "Invalid cursor")
    end
  end

  it "rejects a cursor with another kind of value in place of a time" do
    [1, -1.5, true, [], [1], {}, { "float" => "NaN" }, { "float" => "x" }, "2026-01-01"].each do |value|
      expect { codec.decode(context, encode_raw(["nc1", 1, value, 1]), target) }
        .to raise_error(GraphQL::ExecutionError, "Invalid cursor"), value.inspect
    end
  end

  it "takes null only as null for a nullable column" do
    nullable = schema_with(order: { edited_at: :asc }).query.fields["posts"].type.unwrap
                                                      .nested_connection_configs[:comments][nil].target(Post)
    expect(codec.decode(context, encode_raw(["nc1", 1, nil, 2]), nullable).values).to eq([nil, 2])
    expect { codec.decode(context, encode_raw(["nc1", 1, "not a time", 2]), nullable) }
      .to raise_error(GraphQL::ExecutionError, "Invalid cursor")
  end
end
