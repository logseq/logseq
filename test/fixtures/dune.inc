(rule
 (target unicode_samples.ml)
 (action
  (with-stdout-to %{target}
   (run python3 %{dep:fixtures/unicode_samples.py} %{dep:fixtures/unicode.json}))))
