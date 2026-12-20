# frozen_string_literal: true

module TestData
  BASE_TIME = Time.utc(2026, 1, 1)

  def create_post(comment_count, title: "post", **comment_attributes)
    post = Post.create!(title: title)
    comment_count.times do |i|
      Comment.create!(post: post, body: "#{title}-c#{i}", created_at: BASE_TIME + i, **comment_attributes)
    end
    post
  end
end

RSpec.configure { |config| config.include TestData }
