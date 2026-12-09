require "rails_helper"

RSpec.describe Thinking::WebSearchTool do
  around do |example|
    original = ENV["GEMINI_ALLOW_GROUNDING"]
    example.run
  ensure
    ENV["GEMINI_ALLOW_GROUNDING"] = original
  end

  it "is disabled by default and does not call Gemini API" do
    ENV.delete("GEMINI_ALLOW_GROUNDING")
    allow(Gemini::Client).to receive(:new)

    expect(described_class.enabled?).to be(false)
    result = described_class.execute("Ruby 4.0", llm_client: nil)

    expect(result[:error]).to include("無効化")
    expect(Gemini::Client).not_to have_received(:new)
  end

  it "enables only when GEMINI_ALLOW_GROUNDING is true" do
    ENV["GEMINI_ALLOW_GROUNDING"] = "true"

    expect(described_class.enabled?).to be(true)
  end
end
