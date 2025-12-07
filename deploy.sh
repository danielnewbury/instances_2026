#!/bin/bash

###########################
# Multi-Cloud Deployment Script
###########################

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AWS_DIR="$SCRIPT_DIR/aws"
GCP_DIR="$SCRIPT_DIR/gcp"

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

print_header() {
    echo -e "${BLUE}================================${NC}"
    echo -e "${BLUE}  Multi-Cloud Deployment Tool${NC}"
    echo -e "${BLUE}================================${NC}"
    echo ""
}

deploy_aws() {
    echo -e "${GREEN}Deploying to AWS...${NC}"
    cd "$AWS_DIR"
    terraform init -upgrade
    terraform validate
    terraform apply -auto-approve
    cd "$SCRIPT_DIR"

    # --- ADD THIS LINE ---
    run_ansible_phase 
    # ---------------------
}

deploy_gcp() {
    echo -e "${GREEN}Deploying to GCP...${NC}"
    
    # Check for GCP credentials
    if [ -z "$GOOGLE_APPLICATION_CREDENTIALS" ]; then
        echo -e "${YELLOW}Warning: GOOGLE_APPLICATION_CREDENTIALS not set${NC}"
        echo "Please set it: export GOOGLE_APPLICATION_CREDENTIALS=~/gcp-terraform-key.json"
        exit 1
    fi
    
    cd "$GCP_DIR"
    terraform init -upgrade
    terraform validate
    terraform apply -auto-approve
    cd "$SCRIPT_DIR"

    # --- ADD THIS LINE ---
    run_ansible_phase 
    # ---------------------
}

deploy_both() {
    echo -e "${GREEN}Deploying to both AWS and GCP...${NC}"
    deploy_aws
    deploy_gcp
    generate_combined_inventory

    # --- ADD THIS LINE ---
    run_ansible_phase 
    # ---------------------
}

destroy_aws() {
    echo -e "${RED}Destroying AWS resources...${NC}"
    cd "$AWS_DIR"
    terraform destroy -auto-approve
    cd "$SCRIPT_DIR"
}

destroy_gcp() {
    echo -e "${RED}Destroying GCP resources...${NC}"
    cd "$GCP_DIR"
    terraform destroy -auto-approve
    cd "$SCRIPT_DIR"
}

destroy_both() {
    echo -e "${RED}Destroying all cloud resources...${NC}"
    destroy_aws
    destroy_gcp
}

show_status() {
    echo -e "${BLUE}=== AWS Status ===${NC}"
    cd "$AWS_DIR"
    terraform show 2>/dev/null || echo "No AWS resources deployed"
    
    echo ""
    echo -e "${BLUE}=== GCP Status ===${NC}"
    cd "$GCP_DIR"
    terraform show 2>/dev/null || echo "No GCP resources deployed"
    cd "$SCRIPT_DIR"
}

generate_combined_inventory() {
    echo -e "${GREEN}Generating combined Ansible inventory...${NC}"
    
    INVENTORY_DIR="$SCRIPT_DIR/ansible/hosts"
    mkdir -p "$INVENTORY_DIR"
    
    COMBINED_INVENTORY="$INVENTORY_DIR/inventory.ini"
    
    # Start fresh
    echo "[multi-cloud]" > "$COMBINED_INVENTORY"
    
    # Add AWS hosts if they exist
    if [ -f "$AWS_DIR/ansible_inventory.ini" ]; then
        grep -v "^\[" "$AWS_DIR/ansible_inventory.ini" | grep -v "^$" >> "$COMBINED_INVENTORY" || true
    fi
    
    # Add GCP hosts if they exist
    if [ -f "$GCP_DIR/ansible_inventory.ini" ]; then
        grep -v "^\[" "$GCP_DIR/ansible_inventory.ini" | grep -v "^$" >> "$COMBINED_INVENTORY" || true
    fi
    
    # Add group sections
    echo "" >> "$COMBINED_INVENTORY"
    echo "[aws_instances]" >> "$COMBINED_INVENTORY"
    if [ -f "$AWS_DIR/ansible_inventory.ini" ]; then
        grep -v "^\[" "$AWS_DIR/ansible_inventory.ini" | grep -v "^$" | awk '{print $1}' >> "$COMBINED_INVENTORY" || true
    fi
    
    echo "" >> "$COMBINED_INVENTORY"
    echo "[gcp_instances]" >> "$COMBINED_INVENTORY"
    if [ -f "$GCP_DIR/ansible_inventory.ini" ]; then
        grep -v "^\[" "$GCP_DIR/ansible_inventory.ini" | grep -v "^$" | awk '{print $1}' >> "$COMBINED_INVENTORY" || true
    fi
    
    echo -e "${GREEN}Combined inventory created at: $COMBINED_INVENTORY${NC}"
}

show_ips() {
    echo -e "${BLUE}=== Instance IPs ===${NC}"
    
    echo -e "${GREEN}AWS:${NC}"
    cd "$AWS_DIR"
    terraform output -json 2>/dev/null | jq -r '.instance_ips.value[]?' 2>/dev/null || echo "No AWS instances"
    
    echo ""
    echo -e "${GREEN}GCP:${NC}"
    cd "$GCP_DIR"
    terraform output -json 2>/dev/null | jq -r '.instance_ips.value[]?' 2>/dev/null || echo "No GCP instances"
    
    cd "$SCRIPT_DIR"
}

show_ssh_commands() {
    echo -e "${BLUE}=== SSH Commands ===${NC}"
    
    echo -e "${GREEN}AWS:${NC}"
    cd "$AWS_DIR"
    terraform output -raw ssh_commands 2>/dev/null || echo "No AWS instances"
    
    echo ""
    echo -e "${GREEN}GCP:${NC}"
    cd "$GCP_DIR"
    terraform output -raw ssh_commands 2>/dev/null || echo "No GCP instances"
    
    cd "$SCRIPT_DIR"
}

show_menu() {
    print_header
    echo "Select an option:"
    echo ""
    echo "  1) Deploy to AWS only"
    echo "  2) Deploy to GCP only"
    echo "  3) Deploy to both AWS and GCP"
    echo "  4) Destroy AWS resources"
    echo "  5) Destroy GCP resources"
    echo "  6) Destroy all resources"
    echo "  7) Show status"
    echo "  8) Show instance IPs"
    echo "  9) Show SSH commands"
    echo " 10) Generate combined inventory"
    echo " 11) Run Ansible playbooks" # <--- NEW OPTION
    echo "  q) Quit"
    echo ""
    echo -n "Enter your choice: "
}

# Run Ansible phase if not skipped and deployments succeeded
run_ansible_wrapper() {
    generate_combined_inventory # Ensure inventory is fresh
    run_ansible_phase
}

run_ansible_phase() {
    echo ""
    echo -e "${BLUE}===== Ansible Phase =====${NC}"

    ANSIBLE_DIR="$SCRIPT_DIR/ansible"
    INVENTORY_FILE="$ANSIBLE_DIR/hosts/inventory.ini"

    if [ ! -f "$INVENTORY_FILE" ]; then
        echo -e "${RED}Error: No Ansible inventory found at $INVENTORY_FILE${NC}"
        echo "Please ensure Terraform generated it correctly."
        return 1
    fi

    cd "$ANSIBLE_DIR"

    echo -e "${GREEN}Running Ansible playbooks...${NC}"
    ansible-playbook -i "$INVENTORY_FILE" playbooks/full-prep.yml
    ansible-playbook -i "$INVENTORY_FILE" playbooks/system-update.yml
    ansible-playbook -i "$INVENTORY_FILE" playbooks/provision-traefik.yml
    ansible-playbook -i "$INVENTORY_FILE" playbooks/provision-backend.yml
    ansible-playbook -i "$INVENTORY_FILE" playbooks/system-update.yml

    echo -e "${GREEN}Ansible configuration complete!${NC}"
}


# Main script
main() {
    while true; do
        show_menu
        read -r choice
        echo ""
        
        case $choice in
            1)
                deploy_aws
                ;;
            2)
                deploy_gcp
                ;;
            3)
                deploy_both
                ;;
            4)
                destroy_aws
                ;;
            5)
                destroy_gcp
                ;;
            6)
                destroy_both
                ;;
            7)
                show_status
                ;;
            8)
                show_ips
                ;;
            9)
                show_ssh_commands
                ;;
            10)
                generate_combined_inventory
                ;;
            11)
                run_ansible_wrapper
                ;;
            q|Q)
                echo "Exiting..."
                exit 0
                ;;
            *)
                echo -e "${RED}Invalid option. Please try again.${NC}"
                ;;
        esac
        
        echo ""
        echo -e "${YELLOW}Press Enter to continue...${NC}"
        read -r
        clear
    done
}

# Run main if not sourced
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main
fi