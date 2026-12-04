# Do not edit. All settings live in deployment.hcl next to this file.
include "root" {
  path = find_in_parent_folders("root.hcl")
}
