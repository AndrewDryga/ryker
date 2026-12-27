import Config

if config_env() == :prod do
  bootstrap = Ryker.Bootstrap.load!()

  config :ryker, Ryker.Repo, bootstrap.repo
  config :ryker, :bootstrap, bootstrap
  config :ryker, :credential_key, bootstrap.credential_key
  config :ryker, :github_public_url, bootstrap.github_public_url
  config :ryker, :webhook_public_url, bootstrap.webhook_public_url
  config :ryker, :control_public_url, bootstrap.control_public_url

  config :ryker, :operator_api,
    read: Ryker.Secret.new(System.get_env("RYKER_OPERATOR_READ_TOKEN")),
    content: Ryker.Secret.new(System.get_env("RYKER_OPERATOR_CONTENT_TOKEN")),
    review: Ryker.Secret.new(System.get_env("RYKER_OPERATOR_REVIEW_TOKEN")),
    write: Ryker.Secret.new(System.get_env("RYKER_OPERATOR_WRITE_TOKEN")),
    operator: System.get_env("RYKER_OPERATOR_SLACK_ID")

  config :logger, level: bootstrap.log_level

  if System.get_env("RYKER_CONTAINER") == "true" do
    config :ryker, :transcriber, Ryker.Transcription.Service
  end
end
