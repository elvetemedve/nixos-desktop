{ pkgs, ... }:
{
  home.packages = with pkgs; [
    affine # A workspace with fully merged docs, whiteboards and databases
    inkscape # Vector graphics editor
    gimp # Graphics editor
    pinta # Simple raster graphics editor
    go # Go toolchain
    gopls # Go language server
    delve # Go debugger
    golangci-lint # Go linter
  ];

  programs.vscode = {
    enable = true;
    profiles.default = {
      extensions = [ pkgs.vscode-extensions.golang.go ];
      userSettings = {
        "go.useLanguageServer" = true;
        "go.lintTool" = "golangci-lint";
        "gopls" = {
          "ui.completion.usePlaceholders" = true;
          "ui.completion.completeUnimported" = true;
          "ui.documentation.hoverKind" = "FullDocumentation";
          "ui.semanticTokens" = true;
          "ui.inlayhint.hints" = {
            parameterNames = true;
            assignVariableTypes = true;
            compositeLiteralFields = true;
          };
        };
        "editor.inlayHints.enabled" = "on";
        "editor.parameterHints.enabled" = true;
        "[go]" = {
          "editor.formatOnSave" = true;
          "editor.codeActionsOnSave"."source.organizeImports" = "explicit";
        };
      };
    };
  };

  programs.helix = {
    enable = true;
    extraPackages = [ pkgs.wl-clipboard ];
    defaultEditor = true;
    settings = {
      editor = {
        line-number = "relative";
      };
      theme = "custom-default";
      keys.insert = {
        S-tab = "unindent";
      };
    };
    themes = {
      custom-theme = {
        inherits = "default";

        "ui.cursor.primary" = { fg = "#666666"; bg = "#ffffff"; };
      };
    };
  };
}

