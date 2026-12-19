defmodule DeployEx.SkillsPackageTest do
  # priv/skills is what the elixir_skills package discovers in a dependency:
  # one SKILL.md router plus references/. The references are copies of
  # .claude/skills made by `mix skills.build`; these tests fail when the copy
  # is stale, so the agent-facing skills never drift from the edited ones.
  use ExUnit.Case, async: true

  @source_dir ".claude/skills"
  @package_dir "priv/skills"
  @references_dir Path.join(@package_dir, "references")

  defp source_skill_names do
    @source_dir
    |> File.ls!()
    |> Enum.filter(&File.dir?(Path.join(@source_dir, &1)))
    |> Enum.sort()
  end

  defp packaged_files(dir) do
    dir
    |> Path.join("**")
    |> Path.wildcard(match_dot: true)
    |> Enum.filter(&File.regular?/1)
    |> Enum.map(&Path.relative_to(&1, dir))
    |> Enum.sort()
  end

  defp router, do: File.read!(Path.join(@package_dir, "SKILL.md"))

  defp router_frontmatter do
    [_, yaml, _] = String.split(router(), ~r/^---\s*$/m, parts: 3)
    YamlElixir.read_from_string!(yaml)
  end

  test "the router names the library with an id elixir_skills accepts" do
    frontmatter = router_frontmatter()

    assert frontmatter["name"] === "deploy-ex"
    assert frontmatter["name"] =~ ~r/^[a-z0-9][a-z0-9-]*$/
    assert String.length(frontmatter["description"]) > 100
  end

  test "packages exactly the skills in .claude/skills" do
    assert source_skill_names() !== []
    assert @references_dir |> File.ls!() |> Enum.sort() === source_skill_names()
  end

  test "each packaged skill is an up-to-date copy of its source, without evals (run mix skills.build)" do
    for name <- source_skill_names() do
      source = Path.join(@source_dir, name)
      packaged = Path.join(@references_dir, name)
      expected = source |> packaged_files() |> Enum.reject(&String.starts_with?(&1, "evals/"))

      assert packaged_files(packaged) === expected, "#{name}: file list differs, run mix skills.build"

      for file <- expected do
        assert File.read!(Path.join(packaged, file)) === File.read!(Path.join(source, file)),
               "#{name}/#{file} is stale, run mix skills.build"
      end
    end
  end

  test "the router links every packaged skill by a path that exists" do
    links = ~r/\]\((references\/[^)]+)\)/ |> Regex.scan(router()) |> Enum.map(&List.last/1)

    assert Enum.sort(links) === Enum.map(source_skill_names(), &"references/#{&1}/SKILL.md")
    assert Enum.all?(links, &File.regular?(Path.join(@package_dir, &1)))
  end

  test "packaged files are real files, not symlinks, so they survive hex and git deps" do
    symlinks =
      @package_dir
      |> Path.join("**")
      |> Path.wildcard(match_dot: true)
      |> Enum.filter(&match?({:ok, %File.Stat{type: :symlink}}, File.lstat(&1)))

    assert symlinks === []
  end
end
