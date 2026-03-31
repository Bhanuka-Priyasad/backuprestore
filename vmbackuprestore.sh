#!/bin/bash

# ==========================================
# Azure Linux VM Backup Restore Validation
# ==========================================

LOGFILE="vm_restore_validation_$(date +%Y%m%d_%H%M%S).log"
TIMEOUT=3600   # 1 hour timeout
CHECK_INTERVAL=30

echo "===== Azure VM Restore Validation =====" | tee -a $LOGFILE
echo "Start Time: $(date)" | tee -a $LOGFILE
echo "" | tee -a $LOGFILE

# -------------------------
# USER INPUT
# -------------------------

read -p "Enter Recovery Vault Resource Group: " VAULT_RG
read -p "Enter Recovery Vault Name: " VAULT_NAME
read -p "Enter VM Name to Restore: " VM_NAME
read -p "Enter Target Resource Group: " TARGET_RG
read -p "Enter Restore Location: " LOCATION
read -p "Enter Isolated VNet Name: " VNET_NAME
read -p "Enter Subnet Name: " SUBNET_NAME

RESTORE_VM_NAME="${VM_NAME}-drtest"

echo "" | tee -a $LOGFILE
echo "Vault: $VAULT_NAME" | tee -a $LOGFILE
echo "VM: $VM_NAME" | tee -a $LOGFILE
echo "Restore VM Name: $RESTORE_VM_NAME" | tee -a $LOGFILE

# -------------------------
# SET VAULT CONTEXT
# -------------------------

echo "Setting vault context..." | tee -a $LOGFILE

az backup vault set \
--name $VAULT_NAME \
--resource-group $VAULT_RG >> $LOGFILE

# -------------------------
# FIND BACKUP ITEM
# -------------------------

echo "Finding backup item..." | tee -a $LOGFILE

ITEM=$(az backup item list \
--vault-name $VAULT_NAME \
--resource-group $VAULT_RG \
--query "[?properties.friendlyName=='$VM_NAME'].name" \
-o tsv)

CONTAINER=$(az backup container list \
--vault-name $VAULT_NAME \
--resource-group $VAULT_RG \
--backup-management-type AzureIaasVM \
--query "[?contains(name,'$VM_NAME')].name" \
-o tsv)

echo "Container: $CONTAINER" | tee -a $LOGFILE
echo "Item: $ITEM" | tee -a $LOGFILE

# -------------------------
# GET LATEST RECOVERY POINT
# -------------------------

echo "Fetching latest recovery point..." | tee -a $LOGFILE

RECOVERY_POINT=$(az backup recoverypoint list \
--vault-name $VAULT_NAME \
--resource-group $VAULT_RG \
--container-name $CONTAINER \
--item-name $ITEM \
--query "sort_by([], &properties.recoveryPointTime)[-1].name" \
-o tsv)

echo "Latest Recovery Point: $RECOVERY_POINT" | tee -a $LOGFILE

# -------------------------
# START RESTORE
# -------------------------

echo "Starting disk restore..." | tee -a $LOGFILE

RESTORE_JOB=$(az backup restore restore-disks \
--vault-name $VAULT_NAME \
--resource-group $VAULT_RG \
--container-name $CONTAINER \
--item-name $ITEM \
--rp-name $RECOVERY_POINT \
--target-resource-group $TARGET_RG \
--query name -o tsv)

echo "Restore Job ID: $RESTORE_JOB" | tee -a $LOGFILE

# -------------------------
# WAIT FOR RESTORE JOB
# -------------------------

echo "Waiting for restore job to complete..." | tee -a $LOGFILE

START_TIME=$(date +%s)

while true
do
    STATUS=$(az backup job show \
    --vault-name $VAULT_NAME \
    --resource-group $VAULT_RG \
    --name $RESTORE_JOB \
    --query properties.status -o tsv)

    echo "Current Restore Status: $STATUS" | tee -a $LOGFILE

    if [[ "$STATUS" == "Completed" ]]; then
        echo "Restore completed successfully." | tee -a $LOGFILE
        break
    fi

    if [[ "$STATUS" == "Failed" ]]; then
        echo "Restore job failed." | tee -a $LOGFILE
        exit 1
    fi

    CURRENT_TIME=$(date +%s)
    ELAPSED=$((CURRENT_TIME - START_TIME))

    if [[ $ELAPSED -gt $TIMEOUT ]]; then
        echo "Restore job timeout." | tee -a $LOGFILE
        exit 1
    fi

    sleep $CHECK_INTERVAL
done

# -------------------------
# FIND RESTORED OS DISK
# -------------------------

echo "Locating restored managed disk..." | tee -a $LOGFILE

OS_DISK=$(az disk list \
--resource-group $TARGET_RG \
--query "[?contains(name,'$VM_NAME')].name" \
-o tsv | head -1)

echo "OS Disk: $OS_DISK" | tee -a $LOGFILE

# -------------------------
# CREATE NIC
# -------------------------

# echo "Creating NIC in isolated network..." | tee -a $LOGFILE

# NIC_NAME="${RESTORE_VM_NAME}-nic"

# az network nic create \
# --resource-group $TARGET_RG \
# --name $NIC_NAME \
# --vnet-name $VNET_NAME \
# --subnet $SUBNET_NAME >> $LOGFILE

# -------------------------
# CREATE NIC WITH STATIC IP
# -------------------------

echo "Creating NIC with static IP..." | tee -a $LOGFILE

NIC_NAME="${RESTORE_VM_NAME}-nic"
STATIC_IP="10.178.5.202"

az network nic create \
--resource-group $TARGET_RG \
--name $NIC_NAME \
--vnet-name $VNET_NAME \
--subnet $SUBNET_NAME \
--private-ip-address $STATIC_IP >> $LOGFILE

echo "NIC created with static IP: $STATIC_IP" | tee -a $LOGFILE

# -------------------------
# CREATE VM FROM DISK
# -------------------------

echo "Creating VM from restored disk..." | tee -a $LOGFILE

az vm create \
--resource-group $TARGET_RG \
--name $RESTORE_VM_NAME \
--attach-os-disk $OS_DISK \
--os-type Linux \
--nics $NIC_NAME \
--location $LOCATION >> $LOGFILE

echo "VM created successfully." | tee -a $LOGFILE

ASSIGNED_IP=$(az network nic show \
--name $NIC_NAME \
--resource-group $TARGET_RG \
--query "ipConfigurations[0].privateIpAddress" \
-o tsv)

echo "Verified NIC IP: $ASSIGNED_IP" | tee -a $LOGFILE

# -------------------------
# HEALTH CHECK
# -------------------------

echo "Waiting for VM boot..." | tee -a $LOGFILE

sleep 60

VM_IP=$(az vm list-ip-addresses \
--name $RESTORE_VM_NAME \
--resource-group $TARGET_RG \
--query "[0].virtualMachine.network.privateIpAddresses[0]" \
-o tsv)

echo "VM Private IP: $VM_IP" | tee -a $LOGFILE

echo "Checking SSH port (22)..." | tee -a $LOGFILE

timeout 5 bash -c "</dev/tcp/$VM_IP/22" &>/dev/null

if [ $? -eq 0 ]; then
    echo "SSH Port OPEN - VM healthy" | tee -a $LOGFILE
else
    echo "SSH Port CLOSED - VM may not be healthy" | tee -a $LOGFILE
fi

# -------------------------
# CLEANUP
# -------------------------

echo "Deleting test VM..." | tee -a $LOGFILE

az vm delete \
--resource-group $TARGET_RG \
--name $RESTORE_VM_NAME \
--yes >> $LOGFILE

echo "Deleting NIC..." | tee -a $LOGFILE

az network nic delete \
--name $NIC_NAME \
--resource-group $TARGET_RG >> $LOGFILE

echo "Cleanup completed." | tee -a $LOGFILE

echo "" | tee -a $LOGFILE
echo "Validation Completed." | tee -a $LOGFILE
echo "Log File: $LOGFILE" | tee -a $LOGFILE
echo "End Time: $(date)" | tee -a $LOGFILE
