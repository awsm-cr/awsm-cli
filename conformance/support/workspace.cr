require "awsm-ast/conformance/driver"
require "file_utils"

# Where tests put what they generate.
module Workspace
  extend self

  # Creates a directory for this run below *work*, which is empty unlike those of earlier
  # runs: guests change files, and must find them as they expect. Returns its full path.
  def create(work : String) : String
    runs = File.join(work, "runs")
    Dir.mkdir_p(runs)
    number = Dir.children(runs).compact_map(&.to_i?).max? || 0
    loop do
      path = File.join(File.realpath(runs), (number += 1).to_s)
      Dir.mkdir(path)
      return path
    rescue File::AlreadyExistsError
      # Another run was faster.
    end
  end

  # Writes a file and the directories above it. One that has this content already is left
  # alone, so that compilers see no change.
  def write(path : String, content : String | Bytes) : Nil
    Dir.mkdir_p(File.dirname(path))
    return if File.file?(path) && File.open(path, &.getb_to_end) == content.to_slice
    File.write(path, content)
  end

  def copy(source : String, target : String) : Nil
    write(target, File.open(source, &.getb_to_end))
  end

  # Every path below *root* with its type and content, without following links.
  def tree(root : String) : Hash(String, {File::Type, Bytes?})
    found = {} of String => {File::Type, Bytes?}
    Dir.glob(File.join(root, "**", "*"), match: File::MatchOptions.glob_default | File::MatchOptions::DotFiles) do |path|
      type = File.info(path, follow_symlinks: false).type
      content = case type
                when .symlink? then File.readlink(path).to_slice
                when .file?    then File.open(path, &.getb_to_end)
                end
      found[Path[path].relative_to(root).to_s] = {type, content}
    end
    found
  end
end
