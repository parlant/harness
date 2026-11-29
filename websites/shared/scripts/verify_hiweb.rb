# frozen_string_literal: true

require "cgi"
require "yaml"

# Read dimensions from WebP VP8 and PNG IHDR headers without image dependencies.
def hiweb_errors(files, root)
  errors = []
  proof = YAML.safe_load_file(File.join(__dir__, "../data/hiweb.yml"))
  native = YAML.safe_load_file(File.join(__dir__, "../data/native_macos.yml"))
  home = files.fetch("/")
  section = home[%r{<section id="hiweb".*?</section>}m].to_s
  native_section = home[%r{<section id="native-macos".*?</section>}m].to_s
  errors << "/: missing hiweb screenshot section" if section.empty?
  errors << "/: missing native macOS screenshot section" if native_section.empty?
  hero_end = home.index('</section>')
  proof_start = home.index('<section id="hiweb"')
  native_start = home.index('<section id="native-macos"')
  install_start = home.index('<section id="install"') || home.index('<section id="download"')
  unless hero_end && proof_start && native_start && install_start &&
         hero_end < proof_start && proof_start < native_start && native_start < install_start
    errors << "/: expected hiweb then native-macos screenshot sections between hero and installation"
  end

  proof.fetch("figures").each do |figure|
    url = "/assets/screenshots/#{figure.fetch('file')}"
    path = root.join(url.delete_prefix("/"))
    unless path.file?
      errors << "Missing screenshot: #{url}"
      next
    end
    bytes = path.binread
    dimensions = nil
    if bytes[0, 4] == "RIFF" && bytes[8, 4] == "WEBP"
      offset = 12
      while offset + 8 <= bytes.bytesize
        size = bytes[offset + 4, 4].unpack1("V")
        if bytes[offset, 4] == "VP8 " && bytes[offset + 11, 3] == "\x9d\x01\x2a".b
          dimensions = bytes[offset + 14, 4].unpack("vv").map { |n| n & 0x3fff }
          break
        end
        offset += 8 + size + (size % 2)
      end
    end
    expected = figure.values_at("width", "height")
    errors << "#{url}: expected WebP dimensions #{expected.inspect}, got #{dimensions.inspect}" unless dimensions == expected
    errors << "#{url}: exceeds 200 KB image budget" if bytes.bytesize > 200_000
    unless section.include?(%(href="#{url}")) && section.include?(%(src="#{url}")) &&
           section.include?(%(alt="#{CGI.escapeHTML(figure.fetch('alt'))}")) &&
           section.include?(%(width="#{expected[0]}" height="#{expected[1]}"))
      errors << "#{url}: missing full-size link or accessible, dimensioned image"
    end
  end

  png_sig = "\x89PNG\r\n\x1a\n".b
  native.fetch("figures").each do |figure|
    url = "/assets/screenshots/#{figure.fetch('file')}"
    path = root.join(url.delete_prefix("/"))
    unless path.file?
      errors << "Missing screenshot: #{url}"
      next
    end
    bytes = path.binread
    dimensions = nil
    if bytes.bytesize >= 24 && bytes[0, 8] == png_sig && bytes[12, 4] == "IHDR"
      dimensions = bytes[16, 8].unpack("NN")
    end
    expected = figure.values_at("width", "height")
    errors << "#{url}: expected PNG dimensions #{expected.inspect}, got #{dimensions.inspect}" unless dimensions == expected
    if dimensions && (dimensions[0] * dimensions[1]) > 5_000_000
      errors << "#{url}: exceeds 5 MP pixel budget"
    end
    unless native_section.include?(%(href="#{url}")) && native_section.include?(%(src="#{url}")) &&
           native_section.include?(%(alt="#{CGI.escapeHTML(figure.fetch('alt'))}")) &&
           native_section.include?(%(width="#{expected[0]}" height="#{expected[1]}"))
      errors << "#{url}: missing full-size link or accessible, dimensioned image"
    end
  end
  errors
end
