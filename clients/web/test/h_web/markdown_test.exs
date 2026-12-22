defmodule HWeb.MarkdownTest do
  use ExUnit.Case, async: true

  alias HWeb.Markdown
  import Phoenix.HTML, only: [safe_to_string: 1]

  describe "render/2" do
    test "renders only session-relative supported media and escapes descriptions and paths" do
      html =
        Markdown.render(
          """
          ![Workspace screenshot](workspace:artifacts/workspace%20preview.png)

          ![Walkthrough](workspace:artifacts/demo.webm)
          """,
          "demo-session"
        )
        |> safe_to_string()

      assert html =~ ~s(<img src="/sessions/demo-session/review/file?)
      assert html =~ "path=artifacts%2Fworkspace+preview.png"
      assert html =~ "preview=media"
      assert html =~ ~s(alt="Workspace screenshot" loading="lazy")
      assert html =~ ~s(<video src="/sessions/demo-session/review/file?)
      assert html =~ ~s(aria-label="Walkthrough" controls playsinline preload="none")
    end

    test "does not embed media outside the current workspace or from arbitrary URLs" do
      for src <- [
            "workspace:../outside.png",
            "workspace:%2Fetc%2Foutside.png",
            "workspace:artifacts/%2e%2e/outside.png",
            "workspace:artifacts/.git/image.png",
            "workspace:artifacts/%00image.png",
            "workspace:artifacts/icon.svg",
            "https://example.org/demo.mp4",
            "//example.org/image.png",
            "/sessions/other/review/file?path=secret.png"
          ] do
        assert safe_to_string(Markdown.render("![Preview](#{src})", "demo-session")) ==
                 "<p>Preview</p>"
      end

      assert safe_to_string(Markdown.render("![Preview](workspace:preview.png)")) ==
               "<p>Preview</p>"
    end
  end

  describe "render/3" do
    test "allows only validated workspace destinations through the host's internal link builder" do
      text = "[Read it](workspace:docs/what%3F%26%22%23.md)"
      link = fn path -> "/sessions/demo?" <> URI.encode_query(file: path, from: "inbox") end
      html = safe_to_string(Markdown.render(text, "demo", link))

      assert html =~ ~s(href="/sessions/demo?file=docs%2Fwhat%3F%26%22%23.md&amp;from=inbox")
      assert html =~ ~s(data-phx-link="patch" data-phx-link-state="push")
      assert html =~ ~s(>Read it</a>)
      assert safe_to_string(Markdown.render(text, "demo")) == "<p>Read it</p>"

      for path <- ["../secret", "/etc/passwd", "x/.git/config", "%2e%2e/x", "%00", "a%5Cb"] do
        assert safe_to_string(Markdown.render("[Don't open](workspace:#{path})", "demo", link)) ==
                 "<p>Don&#39;t open</p>"
      end
    end
  end

  describe "render/1" do
    test "renders headings, lists, links, inline code, and tables" do
      html =
        Markdown.render("""
        ## Summary

        - **Changed** `app.ex`
        - [Docs](https://example.org/docs?a=1&b=2)

        Item | Status
        ---- | ------
        app  | ok
        """)
        |> safe_to_string()

      assert html =~ "<h2>Summary</h2>"

      assert html =~
               "<li><strong>Changed</strong> <span class=\"inline-code\" data-inline-code><code>app.ex</code>"

      assert html =~ ~s(aria-label="Copy inline code")
      assert html =~ ~s(href="https://example.org/docs?a=1&amp;b=2")
      assert html =~ "<table><thead><tr><th>Item</th>"
    end

    test "adds one labeled copy button per code block and one for inline code" do
      html =
        "Inline `example`.\n\n```text\nfirst\n\t  second & <third>\n\n```\n\n    indented"
        |> Markdown.render()
        |> safe_to_string()

      doc = LazyHTML.from_fragment(html)
      selector = "[data-code-block] button[data-copy-btn][type=button]"

      assert doc |> LazyHTML.query(selector) |> LazyHTML.attribute("aria-label") == [
               "Copy code",
               "Copy code"
             ]

      assert LazyHTML.query(doc, "p [data-inline-code] > code") |> LazyHTML.text() == "example"

      assert doc
             |> LazyHTML.query("p [data-inline-code] button[data-copy-btn]")
             |> LazyHTML.attribute("aria-label") == ["Copy inline code"]

      refute html =~ "data-copy-text"
      assert html =~ "<pre><code>first\n\t  second &amp; &lt;third&gt;\n</code></pre>"
      assert html =~ "<pre><code>indented</code></pre>"
    end

    test "escapes inline code and avoids nested buttons inside links" do
      html =
        Markdown.render("`<x & y>` [open `file.txt`](https://example.org)") |> safe_to_string()

      doc = LazyHTML.from_fragment(html)
      assert LazyHTML.query(doc, "[data-inline-code] code") |> LazyHTML.text() == "<x & y>"

      assert LazyHTML.query(doc, "[data-inline-code] button") |> LazyHTML.attribute("aria-label") ==
               ["Copy inline code"]

      assert LazyHTML.query(doc, "a button") |> LazyHTML.attribute("aria-label") == []
      assert html =~ "&lt;x &amp; y&gt;"
    end

    test "renders a partial console fence as copyable text without interpreting its contents" do
      html =
        Markdown.render("```console\n$ echo '<tag>'\n  a  b") |> safe_to_string()

      assert html =~ ~s(<div class="markdown-code-block console-block" data-code-block>)
      assert html =~ ~s(<pre><code>$ echo &#39;&lt;tag&gt;&#39;\n  a  b</code></pre>)
      assert html =~ ~s(aria-label="Copy code")
    end

    test "ignores raw HTML, unsafe links, and image URLs" do
      html =
        Markdown.render("""
        <div id="injected">raw HTML</div>

        Inline <b>text</b> and [unsafe](javascript:alert%281%29).

        ![preview](https://example.org/preview.png)
        """)
        |> safe_to_string()

      refute html =~ "id=\"injected\""
      refute html =~ "<b>"
      refute html =~ "href="
      refute html =~ "<img"
      refute html =~ "https://example.org"
      assert html =~ "Inline &lt;b&gt;text&lt;/b&gt; and unsafe."
      assert html =~ "<p>preview</p>"
    end
  end
end
