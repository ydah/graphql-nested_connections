# frozen_string_literal: true

require "rbs"

RSpec.describe "sig/graphql/nested_connections.rbs" do
  let(:methods) do
    loader = RBS::EnvironmentLoader.new
    loader.add(path: Pathname(__dir__).join("../../sig"))
    builder = RBS::DefinitionBuilder.new(env: RBS::Environment.from_loader(loader).resolve_type_names)
    builder.build_instance(RBS::TypeName.parse("::GraphQL::NestedConnections::DSL")).methods
  end

  %i[nested_connection top_n top_one].each do |name|
    it "has the options of #{name}" do
      type = methods.fetch(name).method_types.first.type
      definitions = name == :nested_connection ? [name] : [name, :top]
      parameters = definitions.flat_map { |m| GraphQL::NestedConnections::DSL.instance_method(m).parameters }
      own = parameters.filter_map { |kind, option| option if %i[key keyreq].include?(kind) }
      # Those of `field`, which nested_connection changes before it passes them on.
      own -= %i[extras connection_extension]
      expect(type.required_keywords.keys + type.optional_keywords.keys).to match_array(own)
    end
  end
end
