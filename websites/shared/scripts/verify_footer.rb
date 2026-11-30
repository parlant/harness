# frozen_string_literal: true

# The CLI/manual link keeps its text name; the shared H mark is decorative.
def footer_errors(files)
  files.filter_map do |route, html|
    footer = html[%r{<footer\b[^>]*class="site-foot"[^>]*>.*?</footer>}m].to_s
    link = footer[%r{<a href="https://hiness\.dev">(.*?)</a>}m, 1].to_s
    unless link.match?(%r{<img\b[^>]*\bsrc="[^"\s]*/assets/mark\.svg"[^>]*\balt=""[^>]*>}) &&
           !link.gsub(/<[^>]+>/, "").strip.empty?
      "#{route}: expected the shared H mark with an empty alt on the hiness.dev footer link"
    end
  end
end
