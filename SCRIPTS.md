# Script conventions

`pipeline.sh`, `promote.sh` and `pin.sh` follow these conventions, so each part stays small and easy to follow.

- **One job per function:** each function's body has five lines of code or fewer.
- **Arguments named first:** a function's first line names its arguments, such as `local folder=$1`.
- **No global changes:** no function changes a global variable. Values set at the top level are read-only, and everything else is passed as an argument or kept in a function's local variables.
- **yq style:** a yq expression of more than one step starts on its own line after the opening quote, with one step per line, each later step starting with `|`. A nested `map({...})` or bracketed group is split over several lines and indented, and the closing quote sits on its own line, followed by the input, such as `' "$report"`.
