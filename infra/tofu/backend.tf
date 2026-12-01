terraform {
  backend "s3" {
    bucket = "tofu-state"
    # The key predates the merge of the lab, platform and pets states into this one (2026-11-30).
    key = "lab/terraform.tfstate"

    # endpoint passed via -backend-config at init time (GARAGE_ENDPOINT in .env)
    region = "garage"

    skip_credentials_validation = true
    skip_metadata_api_check     = true
    skip_region_validation      = true
    use_path_style              = true
  }
}
