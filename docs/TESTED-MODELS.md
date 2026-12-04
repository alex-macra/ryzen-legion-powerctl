# Tested models

Which Lenovo Legion machines legion-powerctl has run on, and how well.
Every row except the development machine's comes from a
[hardware compatibility report](https://github.com/alex-macra/ryzen-legion-powerctl/issues/new?template=compatibility-report.yml)
whose reporter ticked **Listing**, which allows the report to be added here. A report
without that tick stays in its issue and is never copied into this table.

## How a row is added

- The columns are the report form's field labels, and a test fails
  when one of them is no longer a field of the form.
- Each cell is copied from the report as written. A field the reporter left empty reads
  `not recorded`; nothing is filled in from elsewhere or estimated.
- **Report** links the issue. Temperatures, profiles and diagnostic output stay there.
- A newer report for the same model, distribution and version gets its own row; an old
  row is never edited to match it.

## What Outcome means

| Outcome | Meaning |
|---|---|
| Works | The limits applied, and `sudo legion-powerctl status` read them back in force. |
| Works with caveats | They applied, with a limitation the report describes, for example an event that reverts them. |
| Does not work | They could not be applied, or did not take effect. |

**Events that overwrite the limits** lists what the reporter saw revert them.
[FIRMWARE-EVENTS.md](FIRMWARE-EVENTS.md) is the protocol for finding that out one event at
a time; a row only says what its report says.

## Models

| Laptop model | CPU | GPU | Distribution and kernel | legion-powerctl version | RyzenAdj package/version | Outcome | Events that overwrite the limits | Report |
|---|---|---|---|---|---|---|---|---|
| Lenovo Legion Pro 7 16ARX10 | Ryzen 9 9955HX3D | RTX 5080 Laptop GPU | not recorded | not recorded | not recorded | Development machine (informal, no report filed) | not recorded | not recorded |

The first row is the machine the shipped profiles were developed on. Its observations were
informal rather than benchmarks (see [TUNING.md](TUNING.md)), and no report has been filed
for it, so it says nothing about any other model.
