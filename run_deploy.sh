#!/bin/bash
# =====================================================
# run_deploy.sh - Wrapper to set environment variables and run deploy.sh
# =====================================================

# Set environment variables
export ORIGINAL_DIR=$(pwd)
export TERRAFORM_DIR="$ORIGINAL_DIR/terraform"
export ANSIBLE_DIR="$ORIGINAL_DIR/ansible"
export ANSIBLE_INVENTORY="$ORIGINAL_DIR/ansible/hosts/aws/inventory.ini"

# Optional: pass flags to deploy.sh
# For example: --skip-terraform or --skip-ansible
./deploy.sh # --skip-terraform
#./start_stack.sh
