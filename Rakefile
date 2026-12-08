require "rake/testtask"

Rake::TestTask.new(:test) do |task|
  task.libs << "tests"
  task.pattern = "tests/**/*_test.rb"
  task.verbose = false
end

task default: :test