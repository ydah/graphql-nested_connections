# frozen_string_literal: true

require_relative "lib/graphql/nested_connections/version"

Gem::Specification.new do |spec|
  spec.name = "graphql-nested_connections"
  spec.version = GraphQL::NestedConnections::VERSION
  spec.authors = ["ydah"]
  spec.email = ["t.yudai92@gmail.com"]

  spec.summary = "Batch-load nested graphql-ruby connections in two SQL queries, whatever the number of parents."
  spec.description = "Pages each parent's has_many association with one window-function query " \
                     "and counts it with one GROUP BY, on both GraphQL::Execution::Next and the legacy runtime."
  spec.homepage = "https://github.com/ydah/graphql-nested_connections"
  spec.license = "MIT"
  spec.required_ruby_version = ">= 3.3"
  spec.metadata["allowed_push_host"] = "https://rubygems.org"
  spec.metadata["homepage_uri"] = spec.homepage
  spec.metadata["source_code_uri"] = spec.homepage
  spec.metadata["changelog_uri"] = "#{spec.homepage}/blob/master/CHANGELOG.md"
  spec.metadata["rubygems_mfa_required"] = "true"

  # Specify which files should be added to the gem when it is released.
  # The `git ls-files -z` loads the files in the RubyGem that have been added into git.
  gemspec = File.basename(__FILE__)
  spec.files = IO.popen(%w[git ls-files -z], chdir: __dir__, err: IO::NULL) do |ls|
    ls.readlines("\x0", chomp: true).reject do |f|
      (f == gemspec) ||
        f.start_with?(*%w[bin/ Gemfile .gitignore .rspec spec/ .github/ .rubocop.yml],
                      *%w[gemfiles/ benchmark/ docs/ compose.yml])
    end
  end
  spec.bindir = "exe"
  spec.executables = spec.files.grep(%r{\Aexe/}) { |f| File.basename(f) }
  spec.require_paths = ["lib"]

  spec.add_dependency "activerecord", ">= 7.2"
  spec.add_dependency "graphql", ">= 2.6", "< 3"
end
