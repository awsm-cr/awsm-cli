require "./awsm-cli"

cli = Awsm::CLI.new
cli.setup_logger
exit_code = cli.run(ARGV)
exit exit_code
