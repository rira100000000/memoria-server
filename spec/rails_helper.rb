require "spec_helper"
ENV["RAILS_ENV"] ||= "test"
require_relative "../config/environment"
# 手元の .env で claude -p バックエンドを設定していても、テストは既定のまま動かす
ENV.delete("MEMORIA_AGENT_BACKEND")
ENV.delete("LLM_CLI_BACKEND")
ENV.keys.grep(/\A(CLAUDE|CODEX|AGY)_CLI_/).each { |key| ENV.delete(key) }
abort("The Rails environment is running in production mode!") if Rails.env.production?
require "rspec/rails"
require "webmock/rspec"

# Support files
Rails.root.glob("spec/support/**/*.rb").sort_by(&:to_s).each { |f| require f }

begin
  ActiveRecord::Migration.maintain_test_schema!
rescue ActiveRecord::PendingMigrationError => e
  abort e.to_s.strip
end

RSpec.configure do |config|
  config.fixture_paths = [Rails.root.join("spec/fixtures")]
  config.use_transactional_fixtures = true
  config.infer_spec_type_from_file_location!
  config.filter_rails_from_backtrace!

  config.include FactoryBot::Syntax::Methods
  config.include ActiveJob::TestHelper
  config.include ActiveSupport::Testing::TimeHelpers

  config.before(:each) do
    clear_enqueued_jobs
    clear_performed_jobs
  end

  # Disable external HTTP requests by default, allow localhost
  WebMock.disable_net_connect!(allow_localhost: true)
end
