# Zide language artwork

These images identify source files and language settings. The respective projects and trademark owners do not sponsor or endorse Zide.

| Language | Artwork and attribution | Source used for packing |
| --- | --- | --- |
| Zig and ZON | [Zig project logomark](https://github.com/ziglang/logo) by the Zig project. The original mark and its raster conversion are distributed under [CC BY-SA 4.0](https://creativecommons.org/licenses/by-sa/4.0/). | [zig.svg](https://raw.githubusercontent.com/ziglang/logo/master/zig-mark.svg) |
| C++ | [Standard C++ Foundation](https://github.com/isocpp/logos) logo by Jeremy Kratz, used to identify support for C++. See the [terms of use](https://isocpp.org/home/terms-of-use). | [cpp.svg](https://raw.githubusercontent.com/isocpp/logos/refs/heads/master/cpp_logo.svg) |
| C | A Zide-specific blue hexagon and white letter C drawn separately in `c.svg`. The C++ asset above remains unchanged. | Project source |
| Python | [Python Software Foundation](https://www.python.org/community/logos/) logo from python.org. Python and the Python logos are trademarks of the Python Software Foundation. | [python.ico](https://www.python.org/static/favicon.ico) |
| Java | [Icon-Icons, Java 22523](https://icon-icons.com/icon/java/22523). Java is a trademark of Oracle and/or its affiliates. Redistribution terms for this artwork have not been verified. | [java_22523.png](https://images.icon-icons.com/159/PNG/256/java_22523.png) |
| TOML | [TOML project](https://github.com/toml-lang/toml), copyright Tom Preston-Werner. See the [MIT license](TOML-LICENSE.txt). | [toml.png](https://raw.githubusercontent.com/toml-lang/toml/main/logos/toml-200.png) |
| JSON and JSONC | [JSON](https://www.json.org/) logo from json.org. | [json.gif](https://www.json.org/img/json160.gif) |
| HTML | [W3C HTML5 badge](https://www.w3.org/html/logo/) under [CC BY 3.0](https://creativecommons.org/licenses/by/3.0/). | [html.png](https://www.w3.org/html/logo/downloads/HTML5_Badge_256.png) |
| CSS | [CSS-Next Community Group logo](https://github.com/CSS-Next/logo.css), [CC0 1.0](https://creativecommons.org/publicdomain/zero/1.0/). | [css.svg](https://raw.githubusercontent.com/CSS-Next/logo.css/main/css.svg) |
| Markdown | [Markdown Mark](https://github.com/dcurtis/markdown-mark) by Dustin Curtis with contributions by Mac Tyler. The mark is in the public domain. | [markdown.png](https://raw.githubusercontent.com/dcurtis/markdown-mark/master/png/208x128.png) |
| XML | [W3C XML mark](https://www.w3.org/Icons/XML/) from the World Wide Web Consortium. | [xml.png](https://www.w3.org/Icons/XML/xml.png) |
| YAML | [YAML project](https://yaml.org/), copyright 2001–2026 YAML. | [yaml.png](https://yaml.org/assets/logo.png) |
| CMake | [CMake](https://cmake.org/) application icon by Kitware and contributors. See the [BSD license](CMake-LICENSE.txt). | [cmake.png](https://raw.githubusercontent.com/Kitware/CMake/master/Source/QtDialog/CMakeSetup128.png) |
| Go | [Go project wordmark](https://go.dev/blog/go-brand) with surrounding transparent space trimmed. | [go.png](https://go.dev/blog/go-brand/Go-Logo/PNG/Go-Logo_Blue.png) |
| Rust | [Rust Foundation logo](https://rustfoundation.org/policy/rust-trademark-policy/) under [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/). The raster icon is converted to a mask for theme coloring. | [rust.png](https://rust-lang.org/static/images/apple-touch-icon.png) |
| C# | C# icon from the [C# extension for Visual Studio Code](https://github.com/dotnet/vscode-csharp), copyright .NET Foundation and Contributors. See the [MIT license](CSharp-LICENSE.txt). | [csharp.png](https://raw.githubusercontent.com/dotnet/vscode-csharp/refs/heads/main/images/csharpIcon.png) |
| PowerShell | [PowerShell](https://learn.microsoft.com/powershell/) icon from Microsoft Learn. | [powershell.png](https://learn.microsoft.com/media/logos/logo-powershell-core.png) |
| TypeScript and TSX | [TypeScript logo](https://www.typescriptlang.org/branding/) by Microsoft. | [typescript.png](https://www.typescriptlang.org/icons/icon-256x256.png) |
| Gradle | [Gradle](https://gradle.org/) site icon from Gradle, Inc. | [gradle.png](https://gradle.org/assets/icon/favicon-32x32.png) |
| Maven | Colored leaf cropped from the [Apache Maven logo](https://www.apache.org/logos/#maven) of the Apache Software Foundation. | [maven.png](https://www.apache.org/logos/res/maven/maven.png) |
| MLIR | Site icon of the [MLIR project](https://mlir.llvm.org/). | [mlir.png](https://mlir.llvm.org/favicon-32x32.png) |
| MIR and LLVM IR | [LLVM dragon artwork](https://llvm.org/Logo.html), owned by Apple Inc. Derivative icons by Teresa Chang. | [mir.png](https://llvm.org/img/LLVM-Logo-Derivative-4.png) and [llvm_ir.png](https://llvm.org/img/LLVM-Logo-Derivative-5.png) |

ZSS uses the application's own mark. Assembly, shell scripts and CSV files use processor, terminal and table glyphs drawn in `icons.zig`. The packing step retains proportions and renders the marks on 64 × 64 canvases in premultiplied BGRA. Within the Java tile, the cup and steam are scaled to 130% for small tabs. YAML has a white backing for contrast. The monochrome Markdown and Rust marks use the theme's text color. Ordinary builds use the embedded files directly and make no network requests.

To regenerate from verified originals on Windows, place the linked source files under the names in the last column in one directory and run `tools/pack-language-icons.ps1 -Source <directory>` from the Zide checkout. Add `-Language java` to pack only the Java icon. The C drawing is read directly from this source tree. Distributors should include these notices and the TOML, CMake and C# licenses alongside the executable.
