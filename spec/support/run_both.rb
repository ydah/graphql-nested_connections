# frozen_string_literal: true

module RunBoth
  def run_both(query, **)
    legacy = AppSchema.execute(query, **).to_h
    nxt = AppSchema.execute_next(query, **).to_h
    expect(nxt).to eq(legacy)
    nxt
  end
end

RSpec.configure { |config| config.include RunBoth }
